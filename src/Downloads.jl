"""
The `Downloads` module exports a function [`download`](@ref), which provides cross-platform, multi-protocol,
in-process download functionality implemented with [libcurl](https://curl.haxx.se/libcurl/).   It is used
for the `Base.download` function in Julia 1.6 or later.

More generally, the module exports functions and types that provide lower-level control and diagnostic information
for file downloading:
- [`download`](@ref) — download a file from a URL, erroring if it can't be downloaded
- [`request`](@ref) — request a URL, returning a `Response` object indicating success
- [`Response`](@ref) — a type capturing the status and other metadata about a request
- [`RequestError`](@ref) — an error type thrown by `download` and `request` on error
- [`Downloader`](@ref) — an object encapsulating shared resources for downloading
"""
module Downloads

using NetworkOptions
using ArgTools

include("Curl/Curl.jl")
using .Curl

export download, request, Downloader, Response, RequestError, default_downloader!

## public API types ##

"""
    Downloader(; [ grace::Real = 30 ])

`Downloader` objects are used to perform individual `download` operations.
Connections, name lookups and other resources are shared within a `Downloader`.
These connections and resources are cleaned up after a configurable grace period
(default: 30 seconds) since anything was downloaded with it, or when it is
garbage collected, whichever comes first. If the grace period is set to zero,
all resources will be cleaned up immediately as soon as there are no more
ongoing downloads in progress. If the grace period is set to `Inf` then
resources are not cleaned up until `Downloader` is garbage collected.

`download` and `request` can be called from any number of tasks on any threads,
and these tasks can share a `Downloader`, including the default one. A
`Downloader` can have many transfers in flight, but only one thread at a time
drives them, including their TLS processing. If that limits throughput, share
a few `Downloader` objects among the tasks; each has its own connection pool.
Avoid a new `Downloader` per request: connections can't be reused across
requests, and each one keeps its idle connections open for its grace period.
"""
mutable struct Downloader
    multi::Multi
    ca_roots::Union{String, Nothing}
    easy_hook::Union{Function, Nothing}

    Downloader(multi::Multi) = new(multi, get_ca_roots(), EASY_HOOK[])
end
Downloader(; grace::Real=30) = Downloader(Multi(grace_ms(grace)))

function grace_ms(grace::Real)
    grace < 0 && throw(ArgumentError("grace period cannot be negative: $grace"))
    grace <= typemax(UInt64) ÷ 1000 ? round(UInt64, 1000*grace) : typemax(UInt64)
end

function easy_hook(downloader::Downloader, easy::Easy, info::NamedTuple)
    hook = downloader.easy_hook
    hook !== nothing && Base.invokelatest(hook, easy, info)
end

get_ca_roots() = Curl.SYSTEM_SSL ? ca_roots() : ca_roots_path()

function set_ca_roots(downloader::Downloader, easy::Easy)
    ca_roots = downloader.ca_roots
    ca_roots !== nothing && set_ca_roots_path(easy, ca_roots)
end

const DOWNLOAD_LOCK = ReentrantLock()
const DOWNLOADER = Ref{Union{Downloader, Nothing}}(nothing)

"""
`EASY_HOOK` is a modifable global hook to used as the default `easy_hook` on
new `Downloader` objects. This supplies a mechanism to set options for the
`Downloader` via `Curl.setopt`

It is expected to be function taking two arguments: an `Easy` struct and an
`info` NamedTuple with names `url`, `method` and `headers`.
"""
const EASY_HOOK = Ref{Union{Function, Nothing}}(nothing)

"""
    struct Response
        proto   :: String
        url     :: String
        status  :: Int
        message :: String
        headers :: Vector{Pair{String,String}}
    end

`Response` is a type capturing the properties of a successful response to a
request as an object. It has the following fields:

- `proto`: the protocol that was used to get the response
- `url`: the URL that was ultimately requested after following redirects
- `status`: the status code of the response, indicating success, failure, etc.
- `message`: a textual message describing the nature of the response
- `headers`: any headers that were returned with the response

The meaning and availability of some of these responses depends on the protocol
used for the request. For many protocols, including HTTP/S and S/FTP, a 2xx
status code indicates a successful response. For responses in protocols that do
not support headers, the headers vector will be empty. HTTP/2 does not include a
status message, only a status code, so the message will be empty.
"""
struct Response
    proto   :: Union{String, Nothing}
    url     :: String # redirected URL
    status  :: Int
    message :: String
    headers :: Vector{Pair{String,String}}
end

Curl.status_ok(response::Response) = status_ok(response.proto, response.status)

"""
    struct RequestError <: ErrorException
        url      :: String
        code     :: Int
        message  :: String
        response :: Response
    end

`RequestError` is a type capturing the properties of a failed response to a
request as an exception object:

- `url`: the original URL that was requested without any redirects
- `code`: the libcurl error code; `0` if a protocol-only error occurred
- `message`: the libcurl error message indicating what went wrong
- `response`: response object capturing what response info is available

The same `RequestError` type is thrown by `download` if the request was
successful but there was a protocol-level error indicated by a status code that
is not in the 2xx range, in which case `code` will be zero and the `message`
field will be the empty string. The `request` API only throws a `RequestError`
if the libcurl error `code` is non-zero, in which case the included `response`
object is likely to have a `status` of zero and an empty message. There are,
however, situations where a curl-level error is thrown due to a protocol error,
in which case both the inner and outer code and message may be of interest.
"""
struct RequestError <: Exception
    url      :: String # original URL
    code     :: Int
    message  :: String
    response :: Response
end

function Base.showerror(io::IO, err::RequestError)
    print(io, "RequestError: $(error_message(err)) while requesting $(err.url)")
end

function error_message(err::RequestError)
    errstr = err.message
    status = err.response.status
    message = err.response.message
    status_re = Regex(status == 0 ? "" : "\\b$status\\b")

    err.code == Curl.CURLE_OK &&
        return isempty(message) ? "Error status $status" :
            contains(message, status_re) ? message :
                "$message (status $status)"

    isempty(message) && !isempty(errstr) &&
        return status == 0 ? errstr : "$errstr (status $status)"

    isempty(message) && (message = "Status $status")
    isempty(errstr)  && (errstr = "curl error $(err.code)")

    !contains(message, status_re) && !contains(errstr, status_re) &&
        (errstr = "status $status; $errstr")

    return "$message ($errstr)"
end

## download API ##

# Getting file names from URLs and Responses:
include("filenames.jl")

const DEFAULT_FILENAME = "download.txt"

"""
    download(url, [ output = tempname() ];
        [ method = "GET", ]
        [ headers = <none>, ]
        [ timeout = <none>, ]
        [ progress = <none>, ]
        [ verbose = false, ]
        [ debug = <none>, ]
        [ downloader = <default>, ]
        [ easy_hook = <none>, ]
    ) -> output

        url        :: AbstractString
        output     :: Union{AbstractString, AbstractCmd, IO}
        method     :: AbstractString
        headers    :: Union{AbstractVector, AbstractDict}
        timeout    :: Real
        progress   :: (total::Integer, now::Integer) --> Any
        verbose    :: Bool
        debug      :: (type, message) --> Any
        downloader :: Downloader
        easy_hook  :: (easy::Curl.Easy) --> Any

Download a file from the given url, saving it to `output` or if not specified, a
temporary path. The `output` can also be an `IO` handle, in which case the body
of the response is streamed to that handle and the handle is returned. If
`output` is a command, the command is run and output is sent to it on stdin.

If the `downloader` keyword argument is provided, it must be a `Downloader`
object. Resources and connections will be shared between downloads performed by
the same `Downloader` and cleaned up automatically when the object is garbage
collected or there have been no downloads performed with it for a grace period.
See `Downloader` for more info about configuration and usage.

If the `headers` keyword argument is provided, it must be a vector or dictionary
whose elements are all pairs of strings. These pairs are passed as headers when
downloading URLs with protocols that supports them, such as HTTP/S.

The `timeout` keyword argument specifies a timeout for the download to complete in
seconds, with a resolution of milliseconds. By default no timeout is set, but this
can also be explicitly requested by passing a timeout value of `Inf`. Separately,
if 20 seconds elapse without receiving any data, the download will timeout. See
extended help for how to disable this timeout.

If the `progress` keyword argument is provided, it must be a callback function
which will be called whenever there are updates about the size and status of the
ongoing download. The callback must take two integer arguments: `total` and
`now` which are the total size of the download in bytes, and the number of bytes
which have been downloaded so far. Note that `total` starts out as zero and
remains zero until the server gives an indication of the total size of the
download (e.g. with a `Content-Length` header), which may never happen. So a
well-behaved progress callback should handle a total size of zero gracefully.
A callback that can't keep up with the updates is called with the latest values,
skipping the ones in between.

If the `verbose` option is set to true, `libcurl`, which is used to implement
the download functionality will print debugging information to `stderr`. If the
`debug` option is set to a function accepting two `String` arguments, then the
verbose option is ignored and instead the data that would have been printed to
`stderr` is passed to the `debug` callback with `type` and `message` arguments.
The `type` argument indicates what kind of event has occurred, and is one of:
`TEXT`, `HEADER IN`, `HEADER OUT`, `DATA IN`, `DATA OUT`, `SSL DATA IN` or `SSL
DATA OUT`. The `message` argument is the description of the debug event.

## Extended Help

For further customization, use a [`Downloader`](@ref) and
[`easy_hook`s](https://github.com/JuliaLang/Downloads.jl#mutual-tls-using-downloads).
For example, to disable the 20 second timeout when no data is received, you may
use the following:

```jl
downloader = Downloads.Downloader()
downloader.easy_hook = (easy, info) -> Downloads.Curl.setopt(easy, Downloads.Curl.CURLOPT_LOW_SPEED_TIME, 0)

Downloads.download("https://httpbingo.julialang.org/delay/30"; downloader)
```

To set options for a single request without giving up the connections shared by
a `Downloader`, pass an `easy_hook` keyword argument: a function taking the
request's `Curl.Easy` handle. It is called after the downloader's `easy_hook`:

```jl
Downloads.download(url; easy_hook = easy -> Downloads.Curl.setopt(easy, Downloads.Curl.CURLOPT_FOLLOWLOCATION, false))
```

Both hooks run in the task making the request, before the transfer starts. They
may set options with `Curl.setopt`, but must not set the callbacks or callback
data, `CURLOPT_PRIVATE` or `CURLOPT_ERRORBUFFER`, which Downloads relies on, nor
perform or free the handle. If a hook throws, the request is not made and the
error is rethrown.
"""
function download(
    url        :: AbstractString,
    output     :: Union{ArgWrite, Nothing} = nothing;
    method     :: Union{AbstractString, Nothing} = nothing,
    headers    :: Union{AbstractVector, AbstractDict} = Pair{String,String}[],
    timeout    :: Real = Inf,
    progress   :: P = nothing,
    verbose    :: Bool = false,
    debug      :: D = nothing,
    downloader :: Union{Downloader, Nothing} = nothing,
    easy_hook  :: H = nothing,
) :: ArgWrite where {P<:Union{Function, Nothing}, D<:Union{Function, Nothing}, H<:Union{Function, Nothing}}
    # only rename when output is originally empty
    try_rename = false
    if output === nothing
        try_rename = true
        # guess file name from URL (might not be final name)
        name = something(url_filename(url), DEFAULT_FILENAME)
        output = joinpath(mktempdir(), name)
    end
    response = Ref{Response}() #
    path = arg_write(output) do output
        response[] = request(
            url,
            output = output,
            method = method,
            headers = headers,
            timeout = timeout,
            progress = progress,
            verbose = verbose,
            debug = debug,
            downloader = downloader,
            easy_hook = easy_hook,
        )
        status_ok(response[]) && return output
        throw(RequestError(url, Curl.CURLE_OK, "", response[]))
    end
    # fix file suffix based on headers & redirected URL
    if try_rename && ispath(path)
        name = get_filename(response[])
        if name !== nothing
            path′ = joinpath(dirname(path), name)
            @assert dirname(path) == dirname(path′)
            if path != path′
                mv(path, path′)
                path = path′
            end
        end
    end
    return path
end

## request API ##

"""
    request(url;
        [ input = <none>, ]
        [ output = <none>, ]
        [ method = input ? "PUT" : output ? "GET" : "HEAD", ]
        [ headers = <none>, ]
        [ timeout = <none>, ]
        [ progress = <none>, ]
        [ verbose = false, ]
        [ debug = <none>, ]
        [ throw = true, ]
        [ downloader = <default>, ]
        [ interrupt = <none>, ]
        [ easy_hook = <none>, ]
    ) -> Union{Response, RequestError}

        url        :: AbstractString
        input      :: Union{AbstractString, AbstractCmd, IO}
        output     :: Union{AbstractString, AbstractCmd, IO}
        method     :: AbstractString
        headers    :: Union{AbstractVector, AbstractDict}
        timeout    :: Real
        progress   :: (dl_total, dl_now, ul_total, ul_now) --> Any
        verbose    :: Bool
        debug      :: (type, message) --> Any
        throw      :: Bool
        downloader :: Downloader
        interrupt  :: Base.Event
        easy_hook  :: (easy::Curl.Easy) --> Any

Make a request to the given url, returning a `Response` object capturing the
status, headers and other information about the response. The body of the
response is written to `output` if specified and discarded otherwise. For HTTP/S
requests, if an `input` stream is given, a `PUT` request is made; otherwise if
an `output` stream is given, a `GET` request is made; if neither is given a
`HEAD` request is made. For other protocols, appropriate default methods are
used based on what combination of input and output are requested. The following
options differ from the `download` function:

- `input` allows providing a request body; if provided default to `PUT` request
- `progress` is a callback taking four integers for upload and download progress
- `throw` controls whether to throw or return a `RequestError` on request error

Note that unlike `download` which throws an error if the requested URL could not
be downloaded (indicated by non-2xx status code), `request` returns a `Response`
object no matter what the status code of the response is. If there is an error
with getting a response at all, then a `RequestError` is thrown or returned.

If the `interrupt` keyword argument is provided, it must be a `Base.Event` object.
If the transfer is still active when `request` handles the event, it cancels the
transfer, closes the input, and throws a `RequestError` (or returns it, if `throw`
is false). Once the transfer has ended, the event has no effect, even while output
is still being written. The input is otherwise left open, also when the server
replies before the upload has finished. `request` never triggers or resets the
event, so concurrent requests can share it, and later requests can reuse it until
it is triggered. An autoreset `Base.Event(true)` wakes only one waiting request,
whose transfer may already have ended.

On Julia 1.15 and later, cancelling the scope in which `request` runs (which is
what a `^C` in the REPL does) cancels an active transfer, and after cleaning up
`request` throws a `CancellationRequest`, even if `throw` is false. Requests
outside that scope can keep using the same downloader.

The `easy_hook` keyword argument sets libcurl options for this request only; see
the extended help of `download`.
"""
function request(
    url        :: AbstractString;
    input      :: Union{ArgRead, Nothing} = nothing,
    output     :: Union{ArgWrite, Nothing} = nothing,
    method     :: Union{AbstractString, Nothing} = nothing,
    headers    :: Union{AbstractVector, AbstractDict} = Pair{String,String}[],
    timeout    :: Real = Inf,
    progress   :: P = nothing,
    verbose    :: Bool = false,
    debug      :: D = nothing,
    throw      :: Bool = true,
    downloader :: Union{Downloader, Nothing} = nothing,
    interrupt  :: Union{Nothing, Base.Event} = nothing,
    easy_hook  :: H = nothing,
) :: Union{Response, RequestError} where {P<:Union{Function, Nothing}, D<:Union{Function, Nothing}, H<:Union{Function, Nothing}}
    if downloader === nothing
        @lock DOWNLOAD_LOCK begin
            downloader = DOWNLOADER[]
            if downloader === nothing
                downloader = DOWNLOADER[] = Downloader()
            end
        end
    end
    # single assignment to variable used in closure to avoid boxing
    downloader′ = downloader
    have_input = input !== nothing
    have_output = output !== nothing
    input = something(input, devnull)
    output = something(output, devnull)
    _input_size = arg_read_size(input)
    if _input_size === nothing
        # take input_size from content-length header if one is supplied
        _input_size = content_length(headers)
    end
    # single assignment to variable used in closure to avoid boxing
    input_size = _input_size

    progress = p_func(progress, input, output)
    response = Ref{Union{Response, RequestError}}()
    arg_read(input) do input
        arg_write(output) do output
            with_handle(Easy()) do easy
                perform_request!(
                    response, easy, url, input, output, method, headers, timeout,
                    progress, verbose, debug, throw, downloader′, interrupt,
                    have_input, have_output, input_size, easy_hook,
                )
            end
        end
    end
    return response[]
end

# The request itself. This is compiled for each combination of streams and callbacks that
# callers pass, which `juliac --trim` needs to resolve the calls to them, so whatever does
# not depend on their types belongs in `setup_request!` and `finish_request!`.
function perform_request!(
    response    :: Ref{Union{Response, RequestError}},
    easy        :: Easy,
    url         :: AbstractString,
    input       :: IO,
    output      :: IO,
    method      :: Union{AbstractString, Nothing},
    headers     :: Union{AbstractVector, AbstractDict},
    timeout     :: Real,
    progress    :: P,
    verbose     :: Bool,
    debug       :: D,
    throw       :: Bool,
    downloader  :: Downloader,
    interrupt   :: Union{Nothing, Base.Event},
    have_input  :: Bool,
    have_output :: Bool,
    input_size  :: Union{Integer, Nothing},
    request_hook :: H,
) where {P, D, H}
    setup_request!(easy, url, method, headers, timeout, verbose, have_input, have_output, input_size)
    set_debug(easy, debug)
    if have_input && applicable(seek, input, 0)
        set_seeker(easy) do offset
            seek(input, Int(offset))
        end
    end
    progress !== nothing && enable_progress(easy)
    set_ca_roots(downloader, easy)
    info = (url = url, method = method, headers = headers)
    easy_hook(downloader, easy, info)
    request_hook !== nothing && request_hook(easy)

    # do the request
    if add_handle(downloader.multi, easy) != Curl.CURLM_OK
        Curl.check_cancelled()
        return set_response!(response, easy, url, throw)
    end
    interrupted = Ref(false)
    closed = Ref(false)
    interrupt_wait = interrupt === nothing ? nothing : InterruptWait(interrupt)
    interrupt_task = if interrupt_wait !== nothing
        # teardown must be able to release this task after scope cancellation
        Curl.shielded() do
            @async begin
                wait(interrupt_wait) || return
                try
                    # once the transfer has ended the event has no effect
                    @lock downloader.multi.lock begin
                        easy.finished && return
                        interrupted[] = true
                        Curl.cancel!(downloader.multi, easy, Curl.CURLE_ABORTED_BY_CALLBACK)
                    end
                finally
                    if interrupted[]
                        # wakes upload_data if it is blocked reading the input
                        close(input)
                        closed[] = true
                    end
                end
            end
        end
    end
    # A failing task cancels the request, which closes the channels and wakes
    # upload_data if it waits for libcurl. The tasks share this thread and
    # record the first failure without yielding.
    failed = Ref{Union{Task,Nothing}}(nothing)
    spawn(f) = @async try
        f()
    catch
        failed[] === nothing && !interrupted[] && (failed[] = current_task())
        Curl.shielded(() -> Curl.cancel!(downloader.multi, easy))
        rethrow()
    end
    writer = spawn(() -> Curl.download_data(easy, output))
    reporter = if progress !== nothing
        spawn() do
            for prog in easy.progress
                progress(prog...)
            end
        end
    end
    uploader = have_input ? spawn(() -> upload_data(easy, input)) : nothing
    finish_request!(
        easy, downloader, writer, reporter, uploader,
        interrupt_wait, interrupt_task, closed, failed,
    )
    set_response!(response, easy, url, throw)
end

# set the options that don't depend on the types of the streams and callbacks
function setup_request!(
    easy        :: Easy,
    url         :: AbstractString,
    method      :: Union{AbstractString, Nothing},
    headers     :: Union{AbstractVector, AbstractDict},
    timeout     :: Real,
    verbose     :: Bool,
    have_input  :: Bool,
    have_output :: Bool,
    input_size  :: Union{Integer, Nothing},
)
    set_url(easy, url)
    set_timeout(easy, timeout)
    set_verbose(easy, verbose)
    add_headers(easy, headers)

    # libcurl does not set the default header reliably so set it
    # explicitly unless user has specified it, xref
    # https://github.com/JuliaLang/Pkg.jl/pull/2357
    if !any(kv -> lowercase(kv[1]) == "user-agent", headers)
        Curl.add_header(easy, "User-Agent", Curl.USER_AGENT)
    end

    if have_input
        enable_upload(easy)
        if input_size !== nothing
            set_upload_size(easy, input_size)
        end
    else
        set_body(easy, have_output && method != "HEAD")
    end
    method !== nothing && set_method(easy, method)
    return
end

# A request's wait for the caller's interrupt event. `release!` ends it without setting
# the event or taking a signal from another waiter, so that one event can serve many
# requests, also concurrently, and no task stays blocked on it after a request.
@static if VERSION >= v"1.15.0-DEV"
    struct InterruptWait
        event  :: Base.Event
        source :: Base.CancellationTokenSource
    end
    InterruptWait(event::Base.Event) = InterruptWait(event, Base.CancellationTokenSource())

    # whether the event fired before `release!`
    function Base.wait(w::InterruptWait)
        try
            wait(w.event; cancel = Base.CancellationToken(w.source))
            return true
        catch err
            err isa Base.CancellationRequest || rethrow()
            return false
        end
    end

    release!(w::InterruptWait) = (Base.cancel!(w.source); nothing)
else
    # Before 1.15 a wait can't be cancelled, so `release!` takes the waiting task off the
    # event's queue and resumes it, under the lock that guards the queue. This relies on
    # the internals of `Base.Event` and `Threads.Condition`, unchanged from 1.10 to 1.14.
    mutable struct InterruptWait
        const event :: Base.Event
        waiter      :: Union{Task,Nothing}
        released    :: Bool # ended by `release!` before the event fired
        InterruptWait(event::Base.Event) = new(event, nothing, false)
    end

    function Base.wait(w::InterruptWait)
        @lock w.event.notify begin
            w.released && return false
            w.waiter = current_task()
            try
                wait(w.event) # releases the lock while blocked
            finally
                w.waiter = nothing
            end
            return !w.released
        end
    end

    function release!(w::InterruptWait)
        cond = w.event.notify
        @lock cond begin
            t = w.waiter
            if t === nothing
                w.released = true
            elseif t in cond.waitq
                w.released = true
                Base.list_deletefirst!(cond.waitq, t)
                schedule(t)
            end
        end
        return
    end
end

# wait for the transfer and its tasks to end, and rethrow the first failure of a task
function finish_request!(
    easy           :: Easy,
    downloader     :: Downloader,
    writer         :: Task,
    reporter       :: Union{Task, Nothing},
    uploader       :: Union{Task, Nothing},
    interrupt_wait :: Union{InterruptWait, Nothing},
    interrupt_task :: Union{Task, Nothing},
    closed         :: Base.RefValue{Bool},
    failed         :: Base.RefValue{Union{Task, Nothing}},
)
    try
        # the writer ends once the transfer has ended and the output is drained
        join_task(writer)
    finally
        # detach the handle before with_handle frees it, even if the multi lock
        # is contended when the scope has been cancelled
        Curl.shielded() do
            try
                # detaches the handle after completion, or ends the request if
                # waiting was interrupted
                Curl.cancel!(downloader.multi, easy)
                join_task(writer)
                join_task(reporter)
            finally
                if interrupt_wait !== nothing
                    release!(interrupt_wait)
                    join_task(interrupt_task)
                end
                # eof(input) can wait indefinitely on an open stream, so don't
                # wait for the uploader while it is in eof, unless the interrupt
                # closed the input. If eof returns later, upload_data sees that the request
                # has ended before reading anything or touching the handle.
                if uploader !== nothing &&
                        (closed[] || !@lock(downloader.multi.lock, easy.reading))
                    join_task(uploader)
                end
            end
        end
    end
    # report scope cancellation before a failure of the tasks above
    Curl.check_cancelled()
    task = failed[]
    if task === nothing && interrupt_task !== nothing && istaskfailed(interrupt_task)
        task = interrupt_task
    end
    task === nothing || throw(TaskFailedException(task))
    return
end

# set the response or error for a completed transfer or a failed add, throwing if asked
function set_response!(
    response :: Ref{Union{Response, RequestError}},
    easy     :: Easy,
    url      :: AbstractString,
    throw    :: Bool,
)
    response[] = Response(get_response_info(easy)...)
    easy.code == Curl.CURLE_OK && return nothing
    message = get_curl_errstr(easy)
    if easy.code == typemax(Curl.CURLcode)
        # uninitialized code, likely a protocol error
        code = Int(0)
    else
        code = Int(easy.code)
    end
    response[] = RequestError(url, code, message, response[])
    throw && Base.throw(response[])
    return nothing
end

## helper functions ##

# wait for `task` to finish, leaving its failure to the caller
function join_task(task::Union{Task,Nothing})
    task === nothing && return
    try
        wait(task)
    catch err
        err isa TaskFailedException && err.task === task || rethrow()
    end
    return
end

function p_func(progress::Function, input::ArgRead, output::ArgWrite)
    hasmethod(progress, NTuple{4,Int}) && return progress
    hasmethod(progress, NTuple{2,Int}) ||
        throw(ArgumentError("invalid progress callback"))

    input === devnull && output !== devnull &&
        return (total, now, _, _) -> progress(total, now)
    input !== devnull && output === devnull &&
        return (_, _, total, now) -> progress(total, now)

    (dl_total, dl_now, ul_total, ul_now) ->
        progress(dl_total + ul_total, dl_now + ul_now)
end
p_func(progress::Nothing, input::ArgRead, output::ArgWrite) = nothing

arg_read_size(path::AbstractString) = filesize(path)
arg_read_size(io::Base.GenericIOBuffer) = bytesavailable(io)
arg_read_size(::Base.DevNull) = 0
arg_read_size(::Any) = nothing

function content_length(headers::Union{AbstractVector, AbstractDict})
    for (key, value) in headers
        if lowercase(key) == "content-length" && isa(value, AbstractString)
            return tryparse(Int, value)
        end
    end
    return nothing
end

"""
    default_downloader!(
        downloader = <none>
    )

        downloader :: Downloader

Set the default `Downloader`. If no argument is provided, resets the default downloader so that a fresh one is created the next time the default downloader is needed.
This can be called while other tasks make requests; requests that have already
picked up the previous default keep using it.
"""
function default_downloader!(
    downloader :: Union{Downloader, Nothing} = nothing
)
    lock(DOWNLOAD_LOCK) do
        DOWNLOADER[] = downloader
    end
end

# Precompile
let
    d = Downloader()
    url = "file://" * mktemp()[1]
    download(url; downloader=d)
    download(url, IOBuffer(); downloader=d)
    request(url; output=IOBuffer(), interrupt=Base.Event(), downloader=d)
    precompile(Tuple{typeof(Downloads.download), String, String})
    precompile(Tuple{typeof(Downloads.Curl.status_2xx_ok), Int64})
end

end # module
