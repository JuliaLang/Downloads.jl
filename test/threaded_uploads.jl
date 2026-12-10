# Run mixed PUTs and GETs on one Downloader from several threads against a local
# HTTP server. runtests.jl runs this in a subprocess; prints "ok" on success.

using Downloads, Sockets

function serve(sock::TCPSocket)
    try
        while true
            request_line = readline(sock)
            isempty(request_line) && break
            headers = Dict{String,String}()
            while true
                line = readline(sock)
                isempty(line) && break
                key, val = split(line, ':', limit=2)
                headers[lowercase(strip(key))] = strip(val)
            end
            if lowercase(get(headers, "expect", "")) == "100-continue"
                write(sock, "HTTP/1.1 100 Continue\r\n\r\n")
            end
            # PUT: reply with the number of body bytes received
            # GET /?n=N: reply with N bytes
            nbytes = 0
            if occursin("chunked", get(headers, "transfer-encoding", ""))
                while true
                    size = parse(Int, split(readline(sock), ';')[1], base=16)
                    if size == 0
                        readline(sock)
                        break
                    end
                    nbytes += length(read(sock, size))
                    readline(sock)
                end
            else
                nbytes += length(read(sock, parse(Int, get(headers, "content-length", "0"))))
            end
            m = match(r"[?&]n=(\d+)", request_line)
            body = m === nothing ? string(nbytes) : "x"^parse(Int, m[1])
            write(sock, "HTTP/1.1 200 OK\r\nContent-Length: $(sizeof(body))\r\n\r\n", body)
        end
    catch err
        err isa Union{Base.IOError, EOFError} || rethrow()
    finally
        close(sock)
    end
end

server = listen(Sockets.localhost, 0)
port = getsockname(server)[2]
@async while true
    sock = try accept(server) catch; break end
    @async serve(sock)
end

# input of unknown size that arrives in pieces; yielding between writes
# exercises pausing and resuming the upload
function slow_input(nchunks, chunk)
    io = Base.BufferStream()
    @async begin
        for i in 1:nchunks
            write(io, rand(UInt8, chunk))
            yield()
        end
        close(io)
    end
    return io
end

const N = parse(Int, get(ARGS, 1, "200"))
const NCHUNKS, CHUNK = 50, 1000

downloader = Downloader()
tasks = map(1:N) do i
    Threads.@spawn if isodd(i)
        output = IOBuffer()
        request("http://127.0.0.1:$port/upload"; method="PUT", output, downloader,
                input=slow_input(NCHUNKS, CHUNK))
        String(take!(output)) == string(NCHUNKS * CHUNK)
    else
        output = IOBuffer()
        request("http://127.0.0.1:$port/?n=100000"; output, downloader)
        position(output) == 100000
    end
end
all(fetch, tasks) && println("ok")
