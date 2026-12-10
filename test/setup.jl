using Test
using ArgTools
using Sockets
using Downloads
using Downloads: download
using Downloads.Curl
using Downloads.Curl: contains
using Base.Experimental: @sync

include("json.jl")

if isdefined(Test, :detect_closure_boxes)
    @test isempty(Test.detect_closure_boxes(Downloads))
end

function download_body(url::AbstractString; kwargs...)
    sprint() do output
        download(url, output; kwargs...)
    end
end

function download_json(url::AbstractString; kwargs...)
    JSON.parse(download_body(url; kwargs...))
end

function request_body(url::AbstractString; kwargs...)
    resp = nothing
    body = sprint() do output
        resp = request(url; output, kwargs...)
    end
    return resp, body
end

function request_json(url::AbstractString; kwargs...)
    resp, body = request_body(url; kwargs...)
    return resp, JSON.parse(body)
end

function header(hdrs::Dict, hdr::AbstractString)
    hdr = lowercase(hdr)
    for (key, values) in hdrs
        lowercase(key) == hdr || continue
        values isa Vector || error("header value should be a vector")
        length(values) == 1 || error("header value should have length 1")
        return values[1]
    end
    error("header not found")
end

function test_response_string(response::AbstractString, status::Integer)
    m = match(r"^HTTP/\d+(?:\.\d+)?\s+(\d+)\b", response)
    @test m !== nothing
    @test parse(Int, m.captures[1]) == status
end

macro exception(ex)
    quote
        try $(esc(ex))
        catch err
            err
        end
    end
end

# URL escape

function is_url_safe_byte(byte::UInt8)
    0x2d ≤ byte ≤ 0x2e ||
    0x30 ≤ byte ≤ 0x39 ||
    0x41 ≤ byte ≤ 0x5a ||
    0x61 ≤ byte ≤ 0x7a ||
    byte == 0x5f ||
    byte == 0x7e
end

function url_escape(str::Union{String, SubString{String}})
    sprint(sizehint = ncodeunits(str)) do io
        for byte in codeunits(str)
            if is_url_safe_byte(byte)
                write(io, byte)
            else
                write(io, '%', string(byte, base=16, pad=2))
            end
        end
    end
end
url_escape(str::AbstractString) = url_escape(String(str))

const default_server = "https://httpbingo.julialang.org"
const server = get(ENV, "JULIA_TEST_HTTPBINGO_SERVER", default_server)

const file_names = [
    "file",
    "file.txt",
    "with space",
    "single'quote",
    "double\"quote",
    "∀x∃y",
    "∀ x ∃ y",
    "∀ ' ∃ \" ",
]

urls_with_filename(name::AbstractString = "") = [
    string(
        chopsuffix(string(server, path), "/"), '/',
        url_escape(name), query, fragment,
    )
    for path in (isempty(name) ?
        ("", "/", "//", "///", "/anything/", "/anything//") :
        ("/anything/", "/anything//", "/anything/foo/"))
    for query in ("", "?", "?key=value")
    for fragment in ("", "#", "#fragment")
]

function content_disposition_url(pairs::Pair{Symbol,String}...)
    v = "attachment"
    for (enc, name) in pairs
        if enc == :ascii
            @assert isascii(name)
            @assert name[1] ∉ ('\'', '"')
            @assert ';' ∉ name
            v *= "; filename=$name"
        end
        if enc == :ascii_1q
            @assert isascii(name)
            name′ = replace(replace(name, '\\' => "\\\\"), '\'' => "\\'")
            v *= "; filename='$name′'"
        end
        if enc == :ascii_2q
            @assert isascii(name)
            name′ = replace(replace(name, '\\' => "\\\\"), '"' => "\\\"")
            v *= "; filename=\"$name′\""
        end
        if enc == :utf8
            v *= "; filename*=utf-8''" * url_escape(name)
        end
        if enc == :latin1
            name′ = String(map(UInt8, collect(name)))
            v *= "; filename*=iso-8859-1''" * url_escape(name′)
        end
    end
    "$server/response-headers?content-disposition=" * url_escape(v)
end

# An upload source that only reaches EOF when closed, and counts the eof calls
# in progress on it.
mutable struct EndlessInput <: IO
    buf::Base.BufferStream
    reading::Int
end
function EndlessInput(data)
    buf = Base.BufferStream()
    write(buf, data)
    return EndlessInput(buf, 0)
end
function Base.eof(io::EndlessInput)
    io.reading += 1
    try
        return eof(io.buf)
    finally
        io.reading -= 1
    end
end
Base.readavailable(io::EndlessInput) = readavailable(io.buf)
Base.isopen(io::EndlessInput) = isopen(io.buf)
Base.close(io::EndlessInput) = close(io.buf)

# whether a request left data written to its input after it returned unread
function input_left_alone(io::EndlessInput)
    isopen(io) || return false
    write(io.buf, "more")
    left = timedwait(() -> io.reading == 0, 5) === :ok &&
        bytesavailable(io.buf) == 4
    close(io)
    return left
end

# An output whose writes wait until the test releases them.
mutable struct BlockingOutput <: IO
    writing::Bool
    release::Base.Event
end
BlockingOutput() = BlockingOutput(false, Base.Event())
function Base.unsafe_write(io::BlockingOutput, p::Ptr{UInt8}, n::UInt)
    io.writing = true
    wait(io.release)
    io.writing = false
    return n
end

# An output that keeps what is written to it, and whose writes wait until `gate` is
# set and then take `delay` seconds each. `fail` makes released writes throw.
mutable struct GatedOutput <: IO
    io::IOBuffer
    gate::Base.Event
    delay::Float64
    fail::Bool
end
GatedOutput(; delay = 0.0, fail = false) = GatedOutput(IOBuffer(), Base.Event(), delay, fail)
function Base.unsafe_write(out::GatedOutput, p::Ptr{UInt8}, n::UInt)
    wait(out.gate)
    out.fail && error("output failed")
    out.delay > 0 && sleep(out.delay)
    return unsafe_write(out.io, p, n)
end

# Serve every connection with `body`, as fast as the client takes it.
function with_body_server(f, body::Vector{UInt8})
    listener = listen(Sockets.localhost, 0)
    port = getsockname(listener)[2]
    clients = TCPSocket[]
    @async try
        while true
            client = accept(listener)
            push!(clients, client)
            @async try
                readuntil(client, "\r\n\r\n")
                write(client, "HTTP/1.1 200 OK\r\nContent-Length: $(length(body))\r\n",
                    "Connection: close\r\n\r\n")
                write(client, body)
            catch
            finally
                close(client)
            end
        end
    catch
    end
    try
        f("http://127.0.0.1:$port")
    finally
        close(listener)
        foreach(close, clients)
    end
end

# Wait until `f()` is true.
until(f) = while !f() sleep(0.01) end

# Wait until `f()` stops changing, and return its value.
function settled(f; quiet::Real = 0.5)
    value = f()
    while true
        sleep(quiet)
        f() == value && return value
        value = f()
    end
end

# Serve every connection by reading the request head and the start of the body
# if there is one, then, once `ready()`, sending `response` and leaving the
# connection open.
function with_upload_server(f, response::String; ready::Function = () -> true)
    listener = listen(Sockets.localhost, 0)
    port = getsockname(listener)[2]
    clients = TCPSocket[]
    @async try
        while true
            client = accept(listener)
            push!(clients, client)
            @async try
                head = readuntil(client, "\r\n\r\n")
                if occursin(r"^expect:\s*100-continue"im, head)
                    write(client, "HTTP/1.1 100 Continue\r\n\r\n")
                end
                occursin(r"^(transfer-encoding|content-length):"im, head) &&
                    readavailable(client)
                # not replying makes the request, and so the test, time out
                timedwait(ready, 60) === :ok && write(client, response)
            catch
            end
        end
    catch
    end
    try
        f("http://127.0.0.1:$port")
    finally
        close(listener)
        foreach(close, clients)
    end
end

# Serve `GET /delay/<seconds>?id=<id>` like httpbingo, without TLS: reply after the
# delay with the id in a JSON body, then close the connection.
function with_delay_server(f)
    listener = listen(Sockets.localhost, 0)
    port = getsockname(listener)[2]
    @async try
        while true
            client = accept(listener)
            @async try
                m = match(r"^GET /delay/(\d+)\?id=(\d+) ", readuntil(client, "\r\n\r\n"))
                sleep(parse(Int, m[1]))
                body = """{"args": {"id": ["$(m[2])"]}}"""
                write(client, "HTTP/1.1 200 OK\r\nContent-Length: $(sizeof(body))\r\n",
                      "Connection: close\r\n\r\n", body)
            catch
            finally
                close(client)
            end
        end
    catch
    end
    try
        f("http://127.0.0.1:$port")
    finally
        close(listener)
    end
end

# Julia with the environment of these tests. Julia's own `make test` has no active
# project: it finds Downloads through `JULIA_LOAD_PATH`, which a subprocess inherits.
function julia_cmd()
    project = Base.active_project()
    project === nothing ? Base.julia_cmd() : `$(Base.julia_cmd()) --project=$project`
end

# Run `f` in a task and give up on it after `timeout` seconds, so that a hang
# fails the test instead of stalling the suite.
function within(f, timeout::Real = 20)
    task = @async f()
    timedwait(() -> istaskdone(task), timeout) === :ok ||
        error("timed out after $timeout seconds")
    return fetch(task)
end
