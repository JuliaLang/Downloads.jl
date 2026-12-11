mutable struct Multi
    lock   :: ReentrantLock
    handle :: Ptr{Cvoid}
    timer  :: Union{Nothing,Timer}
    timeout :: Union{Nothing,Int}
    easies :: Vector{Easy}
    grace  :: UInt64
    dead   :: Bool # a callback returned -1, so libcurl gave up on this multi

    Multi(grace::Integer = typemax(UInt64)) =
        new(ReentrantLock(), C_NULL, nothing, nothing, Easy[], grace, false)
end

function init!(multi::Multi)
    multi.handle != C_NULL && return
    curl_init()
    # close the handle at exit or when collected; not set up in the constructor, which
    # may have run while precompiling
    @lock MULTIS_LOCK begin
        filter!(m -> m.value isa Multi, MULTIS)
        if !any(m -> m.value === multi, MULTIS)
            push!(MULTIS, WeakRef(multi))
            finalizer(done!, multi)
        end
    end
    multi.handle = curl_multi_init()
    add_callbacks(multi)
    set_defaults(multi)
    nothing
end

function done!(multi::Multi)
    handle = multi.handle
    if handle != C_NULL && !isempty(multi.easies)
        # Detach each easy explicitly: libcurl 8.7.1's curl_multi_cleanup detaches only
        # the head of its msgsent list of completed handles.
        recursive = false
        for easy in copy(multi.easies)
            code = @check curl_multi_remove_handle(handle, easy.handle)
            recursive |= code == CURLM_RECURSIVE_API_CALL
            if code != CURLM_OK && code != CURLM_RECURSIVE_API_CALL
                # libcurl 8.22 can fail after detaching the easy (on a dead multi), in
                # which case removing it again succeeds
                code = curl_multi_remove_handle(handle, easy.handle)
            end
            code == CURLM_OK || continue
            easy.attached = false
            connect_semaphore_release(easy)
            deleteat!(multi.easies, findlast(==(easy), multi.easies)::Int)
        end
        if !isempty(multi.easies)
            # keep the multi alive for the easies libcurl wouldn't remove (e.g. when called
            # from inside one of its callbacks, where cleanup would be refused as well)
            recursive || apply_timeout!(multi)
            return
        end
        unpreserve_handle(multi)
    end
    stoptimer!(multi)
    multi.timeout = nothing
    handle == C_NULL && return
    # Starting from LibCURL v8.10 we have to keep the handle non-NULL before calling the
    # cleanup function (<https://github.com/JuliaLang/Downloads.jl/issues/260>), but doing
    # so with Curl v8.10 causes an assertion failure
    # (<https://github.com/JuliaLang/Downloads.jl/issues/260#issuecomment-2452772273>),
    # that's fixed only with curl 8.11.
    if LIBCURL_VERSION_NUM[] < 0x080b00
        multi.handle = C_NULL
        curl_multi_cleanup(handle)
    else
        curl_multi_cleanup(handle)
        multi.handle = C_NULL
    end
    multi.dead = false
    nothing
end

function stoptimer!(multi::Multi)
    t = multi.timer
    if t !== nothing
        multi.timer = nothing
        close(t)
    end
    nothing
end

# adding & removing easy handles

# Returns the CURLMcode. A failed add ends the request with `request_code(code)`, except
# for an easy that is already attached, whose request is left alone.
function add_handle(multi::Multi, easy::Easy)
    easy.attached && return CURLM_ADDED_ALREADY
    # not under the lock: permits are released under it
    connect_semaphore_acquire(easy)
    lock(multi.lock) do
        # waiting for the lock can be cancelled, but once libcurl may have the
        # handle, the bookkeeping must follow
        shielded() do
            easy.multi = multi
            init!(multi)
            code = @check curl_multi_add_handle(multi.handle, easy.handle)
            if code == CURLM_OK
                isempty(multi.easies) && preserve_handle(multi)
                push!(multi.easies, easy)
                easy.attached = true
            end
            # a recursive call did nothing; whoever made the outer call settles the multi
            code == CURLM_RECURSIVE_API_CALL || settle!(multi, code)
            if code != CURLM_OK
                connect_semaphore_release(easy)
                finish!(easy, request_code(code))
            end
            return code
        end
    end
end

const MULTIS_LOCK = Base.ReentrantLock()
const MULTIS = WeakRef[]

# Workaround for JuliaLang/julia#65497: Julia can crash at exit while another thread still
# compiles, as socket watcher and timer tasks woken by closing the multis may, so the exit
# hook waits for them. Remove this, `track_task`, that wait, and `start_timer` (back to
# `Timer(cb, timeout)`) once all supported Julia versions have JuliaLang/julia#65500.
# A spin lock, because tasks are tracked from libcurl callbacks, which must not yield.
const BACKGROUND_TASKS = Task[]
const BACKGROUND_TASKS_LOCK = Threads.SpinLock()

function track_task(task::Task)
    # a package image can't hold tasks, and on Julia 1.10 it is written before the exit
    # hook runs
    generating_output() && return
    @lock BACKGROUND_TASKS_LOCK begin
        filter!(!istaskdone, BACKGROUND_TASKS)
        push!(BACKGROUND_TASKS, task)
    end
end

# `Timer(cb, timeout)` with its task tracked (see `BACKGROUND_TASKS`). Errors are reported
# from the task itself, since an `errormonitor` task would not be waited for.
function start_timer(cb, timeout::Real)
    timer = Timer(timeout)
    # as with `Timer(cb)`, the timer must outlive the scope that happens to start it
    task = shielded(() -> Task() do
        # Like `Timer(cb)`, return quietly if the timer is closed before it fires: libcurl
        # replaces its timer all the time, and `wait` would throw an EOFError each time,
        # whose backtrace can deadlock with the JIT on 32-bit Windows
        # (JuliaLang/julia#65506, fixed by JuliaLang/julia#65508).
        Base._trywait(timer) || return
        try
            cb(timer)
        catch err
            write(stderr, "Error in Timer:\n")
            showerror(stderr, err, catch_backtrace())
        end
    end)
    task.sticky = current_task().sticky
    track_task(task)
    schedule(task)
    return timer
end

# Returns the CURLMcode. After a failure the easy may still be attached, so the multi
# keeps it until a removal succeeds.
function remove_handle(multi::Multi, easy::Easy)
    lock(multi.lock) do
        easy.attached || return CURLM_OK # e.g. done!(multi) detached it
        code = @check curl_multi_remove_handle(multi.handle, easy.handle)
        connect_semaphore_release(easy)
        if code != CURLM_OK
            code == CURLM_RECURSIVE_API_CALL || settle!(multi, code)
            return code
        end
        easy.attached = false
        deleteat!(multi.easies, findlast(==(easy), multi.easies)::Int)
        isempty(multi.easies) && unpreserve_handle(multi)
        if multi.dead
            fail_multi!(multi, CURLM_ABORTED_BY_CALLBACK)
        elseif !isempty(multi.easies)
            apply_timeout!(multi)
        else
            # with no transfers left, the next add will request a fresh timeout
            multi.timeout = nothing
            stoptimer!(multi)
            # no grace period while precompiling: Julia 1.10 waits for the timer before
            # writing the package image (later versions run the exit hook first)
            if multi.grace <= 0 || generating_output()
                done!(multi)
            else
                start_grace!(multi)
            end
        end
        return code
    end
end

# Close the idle multi after the grace period. libcurl can still request timers for
# connections it shuts down, which replace this one; they re-arm it when done.
function start_grace!(multi::Multi)
    Base.assert_havelock(multi.lock)
    multi.handle != C_NULL && 0 < multi.grace < typemax(multi.grace) || return
    multi.timer = start_timer(multi.grace/1000) do timer
        lock(multi.lock) do
            multi.timer === timer || return
            multi.timer = nothing
            # an add replaces this timer with the timeout libcurl requests;
            # should that request be missing, drive the new transfers
            isempty(multi.easies) ? done!(multi) : do_multi(multi)
        end
    end
    return
end

# End the request, with `code` if given, and detach its handle, in one critical
# section so that no callback for it runs in between. Safe to call again: if the
# removal fails, the easy stays attached and a later call retries it.
function cancel!(multi::Multi, easy::Easy, code::Union{CURLcode,Nothing} = nothing)
    lock(multi.lock) do
        try
            remove_handle(multi, easy)
        finally
            finish!(easy, code)
        end
    end
end

# CURLcode for a request that fails because of a CURLMcode
request_code(code::CURLMcode) =
    code == CURLM_RECURSIVE_API_CALL  ? CURLE_RECURSIVE_API_CALL  :
    code == CURLM_ABORTED_BY_CALLBACK ? CURLE_ABORTED_BY_CALLBACK :
    code == CURLM_OUT_OF_MEMORY       ? CURLE_OUT_OF_MEMORY       :
                                        CURLE_FAILED_INIT

# libcurl gave up on the multi: after a failed socket action "the state of all transfers
# is uncertain", and after a callback returned -1 the timer callback is never called
# again. End every request on it and close it; the next add_handle creates a new one.
# Caller holds multi.lock and is not inside a libcurl callback.
function fail_multi!(multi::Multi, code::CURLMcode)
    Base.assert_havelock(multi.lock)
    easies = copy(multi.easies)
    # detach first, so that callbacks libcurl makes while removing them don't find their
    # requests already finished
    done!(multi)
    for easy in easies
        finish!(easy, request_code(code))
    end
end

# Call with multi.lock held after add, remove or unpause (but not after
# CURLM_RECURSIVE_API_CALL, which comes from inside a callback): fail the multi if libcurl
# gave up on it, else apply the requested timeout.
function settle!(multi::Multi, code::CURLMcode)
    Base.assert_havelock(multi.lock)
    if code == CURLM_ABORTED_BY_CALLBACK || multi.dead
        fail_multi!(multi, CURLM_ABORTED_BY_CALLBACK)
    else
        apply_timeout!(multi)
    end
    return
end

# multi-socket options

function set_defaults(multi::Multi)
    # currently no defaults
end

# multi-socket handle state updates

struct CURLMsg
   msg  :: CURLMSG
   easy :: Ptr{Cvoid}
   code :: CURLcode
end

function check_multi_info(multi::Multi)
    while true
        p = curl_multi_info_read(multi.handle, Ref{Cint}())
        p == C_NULL && return
        message = unsafe_load(convert(Ptr{CURLMsg}, p))
        if message.msg == CURLMSG_DONE
            easy_handle = message.easy
            easy_p_ref = Ref{Ptr{Cvoid}}()
            @check curl_easy_getinfo(easy_handle, CURLINFO_PRIVATE, easy_p_ref)
            easy = unsafe_pointer_to_objref(easy_p_ref[])::Easy
            @assert easy_handle == easy.handle
            finish!(easy, message.code)
        else
            @async @error("curl_multi_info_read: unknown message", message, maxlog=1_000)
        end
    end
end

# curl callbacks

# Hold multi.lock across the socket action and its timer and completion handling.
function do_multi(multi::Multi, sock = CURL_SOCKET_TIMEOUT, flags = 0)
    Base.assert_havelock(multi.lock)
    multi.handle == C_NULL && return # a stale timer or watcher of a closed multi
    code = @check curl_multi_socket_action(multi.handle, sock, flags)
    failed = code != CURLM_OK || multi.dead
    failed || apply_timeout!(multi)
    # read the results first, so that transfers that completed keep them
    check_multi_info(multi)
    failed && fail_multi!(multi, code == CURLM_OK ? CURLM_ABORTED_BY_CALLBACK : code)
    return
end

# Closing a Timer can yield, so timer_callback only records the request and this applies
# it under multi.lock after the libcurl call returns (add, remove, socket action, unpause).
# Even a failed call can deliver a timer request that libcurl will suppress as a duplicate.
function apply_timeout!(multi::Multi)
    Base.assert_havelock(multi.lock)
    timeout = multi.timeout
    timeout === nothing && return
    multi.timeout = nothing
    stoptimer!(multi)
    if timeout < 0
        isempty(multi.easies) && start_grace!(multi)
        return
    end
    multi.timer = start_timer(timeout/1000) do timer
        lock(multi.lock) do
            multi.timer === timer || return
            multi.timer = nothing
            do_multi(multi)
            multi.timer === nothing && isempty(multi.easies) && start_grace!(multi)
        end
    end
    return
end

function timer_callback(
    multi_h    :: Ptr{Cvoid},
    timeout_ms :: Clong,
    multi_p    :: Ptr{Cvoid},
)::Cint
    # keep timer operations in the caller; returning -1 here disables the multi
    multi = unsafe_pointer_to_objref(multi_p)::Multi
    multi.timeout = timeout_ms
    return 0
end

function socket_callback(
    easy_h    :: Ptr{Cvoid},
    sock      :: curl_socket_t,
    action    :: Cint,
    multi_p   :: Ptr{Cvoid},
    watcher_p :: Ptr{Cvoid},
)::Cint
    multi_ref = unsafe_pointer_to_objref(multi_p)
    try
        multi = multi_ref::Multi
        if action ∉ (CURL_POLL_IN, CURL_POLL_OUT, CURL_POLL_INOUT, CURL_POLL_REMOVE)
            @async @error("socket_callback: unexpected action", action, maxlog=1_000)
            multi.dead = true # libcurl doesn't always report the -1 to its caller
            return -1
        end
        if watcher_p != C_NULL
            old_watcher = unsafe_pointer_to_objref(watcher_p)::FDWatcher
            # libcurl forgets a removed socket by itself, and multi.handle is already
            # C_NULL if this comes from curl_multi_cleanup in done!'s pre-8.11 branch
            action == CURL_POLL_REMOVE ||
                @check curl_multi_assign(multi.handle, sock, C_NULL)
            unpreserve_handle(old_watcher)
        end
        if action in (CURL_POLL_IN, CURL_POLL_OUT, CURL_POLL_INOUT)
            readable = action in (CURL_POLL_IN,  CURL_POLL_INOUT)
            writable = action in (CURL_POLL_OUT, CURL_POLL_INOUT)
            watcher = try
                FDWatcher(OS_HANDLE(sock), readable, writable)
            catch err
                # e.g. EBADF if the socket is already closed (#253)
                @async @error("socket_callback: cannot watch socket", sock, err=err, maxlog=1_000)
                nothing
            end
            watching = false
            if watcher !== nothing
                preserve_handle(watcher)
                watcher_p = pointer_from_objref(watcher)
                if !iszero(@check curl_multi_assign(multi.handle, sock, watcher_p))
                    # curl will never pass this watcher back, so close it now (#313)
                    unpreserve_handle(watcher)
                    close(watcher)
                else
                    watching = true
                    # a request can create this watcher when it resumes an upload,
                    # and the watcher must outlive that request's scope to serve
                    # the other transfers on the socket
                    task = shielded(() -> @async while watcher.readable || watcher.writable # isopen(watcher)
                        events = try
                            wait(watcher)
                        catch err
                            err isa EOFError && return
                            err isa Base.IOError || rethrow()
                            FileWatching.FDEvent()
                        end
                        flags = CURL_CSELECT_IN  * isreadable(events) +
                                CURL_CSELECT_OUT * iswritable(events) +
                                CURL_CSELECT_ERR * (events.disconnect || events.timedout)
                        lock(multi.lock) do
                            watcher.readable || watcher.writable || return # !isopen
                            do_multi(multi, sock, flags)
                        end
                    end)
                    errormonitor(task)
                    track_task(task)
                end
            end
            if !watching
                # Returning -1 would disable the whole multi. Let libcurl check the socket
                # after the callback returns. Its number may have been reused by then, and
                # a bare CURL_CSELECT_ERR fails the transfer on libcurl 8.7.1.
                task = shielded(() -> @async lock(multi.lock) do
                    multi.handle == C_NULL && return
                    do_multi(multi, sock, 0)
                end)
                errormonitor(task)
                track_task(task)
            end
        end
        @isdefined(old_watcher) && close(old_watcher)
        return 0
    catch err
        @async @error("socket_callback: unexpected error", err=err, maxlog=1_000)
        multi_ref isa Multi && (multi_ref.dead = true)
        return -1
    end
end

function add_callbacks(multi::Multi)
    multi_p = pointer_from_objref(multi)

    # set timer callback
    timer_cb = @cfunction(timer_callback, Cint, (Ptr{Cvoid}, Clong, Ptr{Cvoid}))
    setopt(multi, CURLMOPT_TIMERFUNCTION, timer_cb)
    setopt(multi, CURLMOPT_TIMERDATA, multi_p)

    # set socket callback
    socket_cb = @cfunction(socket_callback,
        Cint, (Ptr{Cvoid}, curl_socket_t, Cint, Ptr{Cvoid}, Ptr{Cvoid}))
    setopt(multi, CURLMOPT_SOCKETFUNCTION, socket_cb)
    setopt(multi, CURLMOPT_SOCKETDATA, multi_p)
end
