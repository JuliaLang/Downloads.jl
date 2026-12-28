include("setup.jl")

# Substitute an unopened descriptor once to reproduce #253 while the real socket stays
# open but unwatched. Use a positive number: the deferred socket action reaches libcurl's
# socket hash, which crashes on a negative descriptor in 8.22.
const UNWATCHABLE_SOCKET_OF = Ref{Ptr{Cvoid}}(C_NULL)

function failing_socket_callback(
    easy_h    :: Ptr{Cvoid},
    sock      :: Curl.curl_socket_t,
    action    :: Cint,
    multi_p   :: Ptr{Cvoid},
    watcher_p :: Ptr{Cvoid},
)::Cint
    if easy_h == UNWATCHABLE_SOCKET_OF[] && action != Curl.CURL_POLL_REMOVE &&
            watcher_p == C_NULL
        UNWATCHABLE_SOCKET_OF[] = C_NULL
        sock = Curl.curl_socket_t(typemax(Int16))
    end
    return Curl.socket_callback(easy_h, sock, action, multi_p, watcher_p)
end

# Socket callback that returns -1, as socket_callback does on an unexpected error, so
# that libcurl gives up on the multi. It forwards CURL_POLL_REMOVE, so that the watchers
# of the real callback still get closed.
function failing_multi_socket_callback(
    easy_h    :: Ptr{Cvoid},
    sock      :: Curl.curl_socket_t,
    action    :: Cint,
    multi_p   :: Ptr{Cvoid},
    watcher_p :: Ptr{Cvoid},
)::Cint
    action == Curl.CURL_POLL_REMOVE || return -1
    return Curl.socket_callback(easy_h, sock, action, multi_p, watcher_p)
end

expected_arg(arg) = arg
@static if isdefined(ArgTools, :FileSpec)
    expected_arg(arg::ArgTools.FileSpec) = arg.path
end

@testset "Downloads.jl" begin
    @testset "libcurl configuration" begin
        julia = "$(VERSION.major).$(VERSION.minor)"
        @test Curl.USER_AGENT == "curl/$(Curl.CURL_VERSION) julia/$julia"
        if Curl.CURL_VERSION < v"8.15"
            @test Curl.SYSTEM_SSL == Sys.iswindows() | Sys.isapple()
        else
            # Starting with curl 8.15 we use OpenSSL on Apple platforms, which
            # uses the system trust store when built with Apple SecTrust
            apple_sectrust = "AppleSecTrust" in Curl.CURL_FEATURE_NAMES
            @test Curl.SYSTEM_SSL == Sys.iswindows() | (Sys.isapple() & apple_sectrust)
        end
        if Curl.SYSTEM_SSL && !haskey(ENV, "JULIA_SSL_CA_ROOTS_PATH") &&
                !haskey(ENV, "SSL_CERT_DIR") && !haskey(ENV, "SSL_CERT_FILE")
            @test Downloads.Downloader().ca_roots === nothing
        end
    end

    @testset "API coverage" begin
        value = "Julia is great!"
        base64 = "SnVsaWEgaXMgZ3JlYXQh"
        url = "$server/base64/$base64"
        headers = ["Foo" => "Bar"]
        # test with one argument
        path = download(url)
        @test isfile(path)
        @test value == read(path, String)
        rm(path)
        # with headers
        path = download(url; headers)
        @test isfile(path)
        @test value == read(path, String)
        rm(path)
        # test with two arguments
        arg_writers() do path, output
            @arg_test output begin
                @test expected_arg(output) == download(url, output)
            end
            @test isfile(path)
            @test value == read(path, String)
            rm(path)
            # with headers
            @arg_test output begin
                @test expected_arg(output) == download(url, output; headers)
            end
            @test isfile(path)
            @test value == read(path, String)
            rm(path)
        end

        # not an API test, but a convenient place to test this
        @testset "follow redirects" begin
            redirect = "$server/redirect-to?url=$(url_escape(url))"
            path = download(redirect)
            @test isfile(path)
            @test value == read(path, String)
            rm(path)
        end
    end

    @testset "get request" begin
        url = "$server/get"
        json = download_json(url)
        @test json["url"] == url
        resp = request(url)
        @test resp isa Response
        @test resp.proto == "https"
        @test resp.status == 200
    end

    # https://github.com/JuliaLang/Downloads.jl/issues/131
    @testset "head request" begin
        # newer httpbingo versions send no content-length for HEAD /image/jpeg (#210)
        url = server * "/range/1024"
        output = IOBuffer()
        resp = request(url; method="HEAD", output)
        @test resp isa Response
        @test resp.proto == "https"
        @test resp.status == 200
        @test isempty(take!(output)) # no output from a `HEAD`
        len = parse(Int, Dict(resp.headers)["content-length"])

        # when we make a `GET` instead of a `HEAD`, we get a body with the content-length
        # returned from the `HEAD` request.
        resp = request(url; method="GET", output)
        bytes = take!(output)
        @test length(bytes) == len
    end

    @testset "put request" begin
        url = "$server/put"
        data = "Hello, world!"
        resp, json = request_json(url, input=IOBuffer(data))
        @test json["url"] == url
        @test json["data"] == data
    end

    @testset "post request" begin
        url = "$server/post"
        data = "Hello, world!"
        resp, json = request_json(url, input=IOBuffer(data), method="POST")
        @test json["url"] == url
        @test json["data"] == data
    end

    @testset "put from file" begin
        url = "$server/put"
        file = tempname()
        write(file, "Hello, world!")
        resp, json = request_json(url, input=file)
        @test json["url"] == url
        @test json["data"] == read(file, String)
        rm(file)
    end

    @testset "put from io" begin
        url = "$server/put"
        file = tempname()
        write(file, "Hello, world!")
        len = filesize(file)
        for headers in [Pair{String,String}[], ["Content-Length" => "$len"]]
            open(file) do io
                events = Pair{String,String}[]
                debug(type, msg) = push!(events, type => msg)
                resp, json = request_json(url; input=io, debug, headers)
                @test json["url"] == url
                @test json["data"] == read(file, String)
                header_out(hdr::String) = any(events) do (type, msg)
                    type == "HEADER OUT" && hdr in map(lowercase, split(msg, "\r\n"))
                end
                chunked = header_out("transfer-encoding: chunked")
                content_length = header_out("content-length: $len")
                if isempty(headers)
                    @test chunked && !content_length
                else
                    @test !chunked && content_length
                end
            end
        end
        rm(file)
    end

    @testset "redirected get" begin
        url = "$server/get"
        redirect = "$server/redirect-to?url=$(url_escape(url))"
        json = download_json(url)
        @test json["url"] == url
    end

    @testset "redirected put" begin
        url = "$server/put"
        redirect = "$server/redirect-to?url=$(url_escape(url))"
        data = "Hello, world!"
        resp, json = request_json(redirect, input=IOBuffer(data))
        @test json["url"] == url
        @test json["data"] == data

        # Consume the PUT body before returning 307 so libcurl must invoke seek_callback.
        listener = listen(Sockets.localhost, 0)
        local_url = "http://127.0.0.1:$(getsockname(listener)[2])"
        received = String[]
        server_task = @async begin
            for (expected, status, extra) in (
                ("PUT /", "307 Temporary Redirect", "Location: /retry\r\n"),
                ("PUT /retry", "200 OK", ""),
            )
                client = accept(listener)
                try
                    headers = readuntil(client, "\r\n\r\n")
                    @test startswith(headers, expected * " HTTP/")
                    push!(received, String(read(client, sizeof(data))))
                    write(client, "HTTP/1.1 $status\r\nConnection: close\r\n",
                          extra, "Content-Length: 0\r\n\r\n")
                finally
                    close(client)
                end
            end
        end
        try
            resp = request(local_url; input=IOBuffer(data), output=IOBuffer(), timeout=10)
            @test resp isa Response && resp.status == 200
        finally
            close(listener)
            wait(server_task)
        end
        @test received == [data, data]
    end

    @testset "redirected post" begin
        url = "$server/post"
        redirect = "$server/redirect-to?url=$(url_escape(url))"
        data = "Hello, world!"
        resp, json = request_json(redirect, input=IOBuffer(data), method="POST")
        @test json["url"] == url
        @test json["data"] == data
    end

    @testset "redirected put from file" begin
        url = "$server/put"
        redirect = "$server/redirect-to?url=$(url_escape(url))"
        file = tempname()
        write(file, "Hello, world!")
        resp, json = request_json(redirect, input=file)
        @test json["url"] == url
        @test json["data"] == read(file, String)
    end

    @testset "headers" begin
        url = "$server/headers"

        @testset "set headers" begin
            headers = ["Foo" => "123", "Header" => "VaLuE", "Empty" => ""]
            json = download_json(url; headers)
            for (key, value) in headers
                @test header(json["headers"], key) == value
            end
            @test header(json["headers"], "Accept") == "*/*"
            @test header(json["headers"], "User-Agent") == Curl.USER_AGENT
        end

        @testset "override default header" begin
            headers = [
                "Accept"     => "application/tar"
                "User-Agent" => "MyUserAgent/1.0"
            ]
            json = download_json(url; headers)
            @test header(json["headers"], "Accept") == "application/tar"
            @test header(json["headers"], "User-Agent") == "MyUserAgent/1.0"
        end

        @testset "override default header with empty value" begin
            headers = [
                "Accept"     => ""
                "User-Agent" => ""
            ]
            json = download_json(url; headers)
            @test header(json["headers"], "Accept") == ""
            @test header(json["headers"], "User-Agent") == ""
        end

        @testset "delete default header" begin
            headers = [
                "Accept"     => nothing
                "User-Agent" => nothing
            ]
            json = download_json(url; headers)
            @test !("Accept" in keys(json["headers"]))
            @test !("User-Agent" in keys(json["headers"]))
        end

        @testset "HTTP/2 user agent bug" begin
            json = download_json(url)
            @test header(json["headers"], "User-Agent") == Curl.USER_AGENT
            @sync for _ = 1:2
                @async begin
                    json = download_json(url)
                    @test header(json["headers"], "User-Agent") == Curl.USER_AGENT
                end
            end
        end
    end

    @testset "download file names" begin
        @testset "url_filename helper" begin
            for url in urls_with_filename()
                @test nothing === Downloads.url_filename(url)
            end
            for name in file_names,
                url in urls_with_filename(name)
                if Sys.iswindows() && '"' in name
                    @test nothing === Downloads.url_filename(url)
                else
                    @test name === Downloads.url_filename(url)
                end
            end
            # URLs that we shouldn't get a file name from
            for url in [
                "",
                "abc",
                "abc.txt",
                "abc:def",
                "file:/",
                "file://",
                "file:///",
                "$server/anything/%",
                "$server/anything/%.txt",
                "$server/anything/%0.txt",
            ]
                @test nothing === Downloads.url_filename(url)
            end
        end
        # set a more unique default file name
        default = Downloads.DEFAULT_FILENAME
        @testset "from URL" begin
            for url in rand(urls_with_filename(), 10)
                @test default == splitdir(download(url))[2]
                url′ = "$server/redirect-to?url="*url_escape(url)
                # would be reasonable for this to be `default` too but
                # currently we use the name from the original URL
                @test Downloads.url_filename(url′) ==
                    splitdir(download(url′))[2]
            end
            for name in file_names
                Sys.iswindows() && '"' in name && continue
                for url in rand(urls_with_filename(name), 3)
                    @test name == splitdir(download(url))[2]
                    url′ = "$server/redirect-to?url="*url_escape(url)
                    @test name == splitdir(download(url′))[2]
                end
            end
        end
        @testset "unsafe names in URLs" begin
            bad_names = [
                url_escape(".")
                url_escape("..")
                url_escape("\a")
                "%ff"
                "%ff.txt"
            ]
            if Sys.iswindows()
                push!(bad_names, url_escape("file."))
                push!(bad_names, url_escape("file "))
                push!(bad_names, url_escape("file:txt"))
                push!(bad_names, url_escape("CON"))
                push!(bad_names, url_escape("LPT1.txt"))
            end
            for name in bad_names
                url = "$server/anything/$name"
                @test default == splitdir(download(url))[2]
            end
        end
        @testset "from content disposition" begin
            for name in file_names
                Sys.iswindows() && '"' in name && continue
                url = content_disposition_url(:utf8 => name)
                @test name == splitdir(download(url))[2]
                isascii(name) || continue
                url = content_disposition_url(:ascii => name)
                @test name == splitdir(download(url))[2]
                url = content_disposition_url(:ascii_1q => name)
                @test name == splitdir(download(url))[2]
                url = content_disposition_url(:ascii_2q => name)
                @test name == splitdir(download(url))[2]
            end
            let name = "ÿ.txt"
                url = content_disposition_url(:latin1 => name)
                @test name == splitdir(download(url))[2]
            end
            let name = "y.txt", name⁺ = "ÿ.txt"
                url = content_disposition_url(:ascii => name, :utf8 => name⁺)
                @test name⁺ == splitdir(download(url))[2]
                url = content_disposition_url(:ascii => name, :latin1 => name⁺)
                @test name⁺ == splitdir(download(url))[2]
                url = content_disposition_url(:utf8 => name⁺, :ascii => name)
                @test name⁺ == splitdir(download(url))[2]
                url = content_disposition_url(:latin1 => name⁺, :ascii => name)
                @test name⁺ == splitdir(download(url))[2]
                url = content_disposition_url(:latin1 => name, :utf8 => name⁺)
                @test name⁺ == splitdir(download(url))[2]
                url = content_disposition_url(:utf8 => name, :latin1 => name⁺)
                @test name⁺ == splitdir(download(url))[2]
            end
            let name = "valid.txt", name⁺ = "invalid\0.txt"
                url = content_disposition_url(:ascii => name, :utf8 => name⁺)
                @test name == splitdir(download(url))[2]
            end
        end
        @testset "invalid content disposition" begin
            # invalid content disposition header syntax
            values = [
                "\a\b"
                "inline"
                "attachment"
                "attachment; filename"
                "attachment; filename='"
                "attachment; filename=\""
                "attachment; filename='unclosed"
                "attachment; filename=\"unclosed"
                "attachment; filename*=name.txt"
                "attachment; filename*='name.txt'"
                "attachment; filename*=\"name.txt\""
                "attachment; filename*=utf-8''%"
                "attachment; filename*=utf-8''%.txt"
            ]
            bad_names = [
                ""
                "."
                ".."
                "foo/bar"
                "foo\0"
                "\a"
                "ding!\v"
            ]
            if Sys.iswindows()
                push!(bad_names, "file.")
                push!(bad_names, "file ")
                push!(bad_names, "file:txt")
                push!(bad_names, "CON")
                push!(bad_names, "LPT1.txt")
            end
            for name in bad_names
                push!(values, "attachment; filename*=utf-8''$(url_escape(name))")
                '\0' in name && continue
                push!(values, "attachment; filename=\"$name\"")
            end
            for value in values
                url = "$server/response-headers?content-disposition="*
                    url_escape(value)
                @test "response-headers" === splitdir(download(url))[2]
            end
        end
    end

    @testset "debug callback" begin
        url = "$server/get"
        events = Pair{String,String}[]
        resp = request(url, debug = (type, msg) -> push!(events, type => msg))
        @test resp isa Response && resp.status == 200
        @test any(events) do (type, msg)
            type == "TEXT" && startswith(msg, r"(Connected to |Connection.* left intact)")
        end
        @test any(events) do (type, msg)
            type == "HEADER OUT" && contains(msg, r"^HEAD /get HTTP/[\d\.+]+\s$"m)
        end
        @test any(events) do (type, msg)
            type == "HEADER IN" && contains(msg, r"^HTTP/[\d\.]+ 200 OK\s*$")
        end

        # Exercise @cfunction Ref{Base.RefValue{F}} with 0-byte singleton and isbits closures,
        # plus clearing the callback with `nothing`.
        singleton_debug(type::String, msg::String) = nothing
        isbits_debug = let n = 1
            (type::String, msg::String) -> n
        end
        @test isbitstype(typeof(singleton_debug)) && sizeof(singleton_debug) == 0
        @test isbitstype(typeof(isbits_debug)) && sizeof(isbits_debug) > 0
        file_url = "file://" * @__FILE__
        @test request(file_url; output=IOBuffer(), debug=singleton_debug).status == 0
        @test request(file_url; output=IOBuffer(), debug=isbits_debug).status == 0
        Curl.with_handle(Curl.Easy()) do easy
            Curl.set_debug(easy, singleton_debug)
            @test easy.debug !== nothing
            Curl.set_debug(easy, nothing)
            @test easy.debug === nothing
        end
    end

    @testset "session support" begin
        downloader = Downloader()

        # This url will redirect to /cookies, which echoes the set cookies as json
        set_cookie_url = "$server/cookies/set?k1=v1&k2=v2"
        cookies = download_json(set_cookie_url; downloader)
        @test get(cookies, "k1", "") == "v1"
        @test get(cookies, "k2", "") == "v2"

        # As the handle is destroyed, subsequent requests have no cookies
        cookie_url = "$server/cookies"
        cookies = download_json(cookie_url; downloader)
        @test isempty(cookies)
    end

    @testset "default_downloader!" begin
        original = Downloads.DOWNLOADER[]
        try
            tripped = false
            url = "$server/get"

            downloader = Downloader()
            downloader.easy_hook = (easy, info) -> tripped = true

            # set default
            default_downloader!(downloader)
            _ = download_body(url)
            @test tripped

            #reset tripwire
            tripped = false

            # reset default
            default_downloader!()
            _ = download_body(url)
            @test !tripped
        finally
            Downloads.DOWNLOADER[] = original
        end
    end

    @testset "per-request easy hook" begin
        url = "$server/get"
        calls = Symbol[]
        downloader = Downloader()
        downloader.easy_hook = (easy, info) -> push!(calls, :downloader)
        hook = easy -> push!(calls, :request)
        @test request(url; downloader, easy_hook = hook).status == 200
        @test calls == [:downloader, :request]
        empty!(calls)
        @test request(url; downloader).status == 200
        @test calls == [:downloader]
        empty!(calls)
        @test !isempty(take!(download(url, IOBuffer(); downloader, easy_hook = hook)))
        @test calls == [:downloader, :request]

        # the options apply to that request only
        noredir = easy -> Curl.setopt(easy, Curl.CURLOPT_FOLLOWLOCATION, false)
        redirect = "$server/redirect-to?url=$(url_escape(url))"
        @test request(redirect; downloader, easy_hook = noredir).status == 302
        @test request(redirect; downloader).status == 200

        # a throwing hook fails the request before it is added, holding nothing;
        # more failures than there are connect permits, then a working request
        for _ in 1:2*Curl.CONNECT_SEMAPHORE.sem_size
            @test_throws ErrorException("boom") request(url; downloader,
                output = IOBuffer(), easy_hook = easy -> error("boom"))
        end
        @test isempty(downloader.multi.easies)
        @test request(url; downloader).status == 200
    end

    @testset "netrc support" begin
        user = "gVvkQiHN62"
        passwd = "dlctfSMTno8n"
        auth_url = "$server/basic-auth/$user/$passwd"
        resp = request(auth_url)
        @test resp isa Response
        @test resp.status == 401  # no succesful authentication

        # Setup .netrc
        hostname = match(r"^\w+://([^/]+)"i, server).captures[1]
        netrc = tempname()
        open(netrc, "w") do io
            write(io, "machine $hostname login $user password $passwd\n")
        end

        # Setup config to point to custom .netrc (normally in ~/.netrc)
        downloader = Downloads.Downloader()
        downloader.easy_hook = (easy, info) ->
            Curl.setopt(easy, Curl.CURLOPT_NETRC_FILE, netrc)

        resp = request(auth_url; downloader, throw=false)
        @test resp isa Response
        @test resp.status == 200  # succesful authentication

        # Cleanup
        rm(netrc)
    end

    @testset "file protocol" begin
        @testset "success" begin
            path = tempname()
            data = rand(UInt8, 256)
            write(path, data)
            temp = download("file://$path")
            @test data == read(temp)
            output = IOBuffer()
            resp = request("file://$path"; output)
            @test resp isa Response
            @test resp.proto == "file"
            @test resp.status == 0
            @test take!(output) == data
            rm(path)
        end
        @testset "failure" begin
            path = tempname()
            @test_throws RequestError download("file://$path")
            @test_throws RequestError request("file://$path")
            output = IOBuffer()
            resp = request("file://$path"; output, throw = false)
            @test resp isa RequestError
        end
    end

    @testset "errors" begin
        @test_throws ArgumentError download("ba\0d")
        @test_throws ArgumentError download("good", "ba\0d")

        err = @exception download("xyz://domain.invalid")
        @test err isa RequestError
        @test err.code != 0
        @test startswith(err.message, "Protocol \"xyz\" not supported")
        @test err.response.proto === nothing

        err = @exception request("xyz://domain.invalid", input = IOBuffer("Hi"))
        @test err isa RequestError
        @test err.code != 0
        @test startswith(err.message, "Protocol \"xyz\" not supported")
        @test err.response.proto === nothing

        err = @exception download("https://domain.invalid")
        @test err isa RequestError
        @test err.code != 0
        @test startswith(err.message, "Could not resolve host")
        if Curl.CURL_VERSION < v"8.10"
            @test err.response.proto === nothing
        else
            @test err.response.proto == "https"
        end

        err = @exception request("https://domain.invalid", input = IOBuffer("Hi"))
        @test err isa RequestError
        @test err.code != 0
        @test startswith(err.message, "Could not resolve host")
        if Curl.CURL_VERSION < v"8.10"
            @test err.response.proto === nothing
        else
            @test err.response.proto == "https"
        end

        err = @exception download("$server/status/404")
        @test err isa RequestError
        @test err.code == 0 && isempty(err.message)
        @test err.response.status == 404
        @test contains(err.response.message, r"^HTTP/\d+(?:\.\d+)?\s+404\b")
        @test err.response.proto === "https"

        resp = request("$server/get", input = IOBuffer("Hi"))
        @test resp isa Response
        @test resp.status == 405
        @test contains(resp.message, r"^HTTP/\d+(?:\.\d+)?\s+405\b")
        @test err.response.proto === "https"

        path = tempname()
        @test_throws RequestError download("$server/status/404", path)
        @test !ispath(path)
    end

    @testset "concurrent requests" begin
        have_lsof = Sys.which("lsof") !== nothing
        count_tcp() = Base.count(contains("TCP"), eachline(`lsof -p $(getpid())`))
        with_delay_server() do server
            for downloader in (nothing, Downloader())
                if have_lsof
                    n_tcp = count_tcp()
                end
                delay = 2
                count = 100
                url = "$server/delay/$delay"
                t = @elapsed @sync for id = 1:count
                    @async begin
                        json = download_json("$url?id=$id"; downloader)
                        @test get(json["args"], "id", nothing) == ["$id"]
                    end
                end
                @test t < 0.9*count*delay
                # the server closes every connection, so none may be left open
                if have_lsof
                    @test n_tcp == count_tcp()
                end
            end
        end
    end

    @testset "upload handoff" begin
        # libcurl can ask for data before the upload task has any to give, and
        # that request must not count as consuming the first piece of input
        input = Base.BufferStream()
        writer = @async begin
            sleep(1)
            write(input, "Hello, world!")
            close(input)
        end
        resp, json = request_json("$server/put"; input, method="PUT")
        wait(writer)
        @test json["data"] == "Hello, world!"

        # the same, deterministically, by calling the read callback by hand
        Curl.with_handle(Curl.Easy()) do easy
            easy.multi = Curl.Multi() # upload_data takes the lock of the easy's multi
            buf = zeros(UInt8, 16)
            read_callback() = GC.@preserve buf easy Curl.read_callback(
                Ptr{Cchar}(pointer(buf)), Csize_t(1), Csize_t(length(buf)),
                pointer_from_objref(easy))
            @test read_callback() == Curl.CURL_READFUNC_PAUSE
            upload = @async upload_data(easy, IOBuffer("abc"))
            timedwait(() -> easy.input !== Curl.EMPTY_BYTE_VECTOR, 5)
            @test easy.input == codeunits("abc")
            @test read_callback() == 3
            @test String(buf[1:3]) == "abc"
            @test read_callback() == Curl.CURL_READFUNC_PAUSE
            timedwait(() -> easy.input === nothing, 5)
            @test read_callback() == 0
            @test timedwait(() -> istaskdone(upload), 5) === :ok
            istaskdone(upload) && wait(upload)
        end
    end

    @testset "threaded uploads" begin
        script = joinpath(@__DIR__, "threaded_uploads.jl")
        cmd = `$(julia_cmd()) --threads=4 $script`
        output = Pipe()
        proc = run(pipeline(cmd, stdout=output, stderr=output), wait=false)
        close(output.in)
        log = @async read(output, String)
        # a regression typically hangs the downloader; fail instead of stalling CI
        exited = timedwait(() -> process_exited(proc), 120) === :ok
        exited || kill(proc, Base.SIGKILL)
        @test exited
        @test success(proc)
        @test first(fetch(log), 1000) == "ok\n"
    end

    @testset "request API" begin
        @testset "basic request usage" begin
            for status in [200, 400, 404]
                url = "$server/status/$status"
                resp, body = request_body(url)
                @test resp.url == url
                @test resp.status == status
                test_response_string(resp.message, status)
                @test all(hdr isa Pair{String,String} for hdr in resp.headers)
                headers = Dict(resp.headers)
                @test "content-length" in keys(headers)
            end
        end

        @testset "custom headers" begin
            url = "$server/response-headers?FooBar=VaLuE"
            resp, body = request_body(url)
            @test resp.url == url
            @test resp.status == 200
            test_response_string(resp.message, 200)
            headers = Dict(resp.headers)
            @test headers["foobar"] == "VaLuE"
        end

        @testset "url for redirect" begin
            url = "$server/get"
            redirect = "$server/redirect-to?url=$(url_escape(url))"
            resp, json = request_json(redirect)
            @test resp.url == url
            @test resp.status == 200
            test_response_string(resp.message, 200)
            @test json["url"] == url
        end

        @testset "timeouts" begin
            url = "$server/delay/2"
            @testset "download" begin
                @test_throws ArgumentError download(url, devnull, timeout = -1)
                @test_throws ArgumentError download(url, devnull, timeout = 0)
                @test_throws RequestError download(url, devnull, timeout = 1)
                @test_throws RequestError download(url, devnull, timeout = 0.5)
                @test_throws RequestError download(url, devnull, timeout = 1e-4)
                @test download(url, devnull, timeout = 100) == devnull
                @test download(url, devnull, timeout = Inf) == devnull
            end
            @testset "request(throw = true)" begin
                @test_throws ArgumentError request(url, timeout = -1)
                @test_throws ArgumentError request(url, timeout = 0)
                @test_throws RequestError request(url, timeout = 1)
                @test_throws RequestError request(url, timeout = 0.5)
                @test_throws RequestError request(url, timeout = 1e-4)
                @test request(url, timeout = 100) isa Response
                @test request(url, timeout = Inf) isa Response
            end
            @testset "request(throw = false)" begin
                @test request(url, throw = false, timeout = 1) isa RequestError
                @test request(url, throw = false, timeout = 0.5) isa RequestError
                @test request(url, throw = false, timeout = 100) isa Response
                @test request(url, throw = false, timeout = Inf) isa Response
            end
            @testset "out of range" begin
                # libcurl rejects some of these when given in seconds
                for timeout in (1e16, typemax(Clong) ÷ 1000 + 1, Float64(typemax(Clong)))
                    @test Curl.set_timeout(Curl.Easy(), timeout) == Curl.CURLE_OK
                end
            end
        end

        @testset "interrupt" begin
            url = "$server/delay/10"
            interrupt = Base.Event()
            download_task = @async request(url; interrupt)
            sleep(0.1)
            @test !istaskdone(download_task)
            notify(interrupt)
            timedwait(()->istaskdone(download_task), 5.0)
            @test istaskdone(download_task)
            @test download_task.result isa RequestError
            @test download_task.result.code == Curl.CURLE_ABORTED_BY_CALLBACK

            interrupt = Base.Event()
            url = "$server/put"
            input=`sh -c 'sleep 15; echo "hello"'`
            download_task = @async request(url; interrupt, input)
            sleep(0.1)
            @test !istaskdone(download_task)
            notify(interrupt)
            timedwait(()->istaskdone(download_task), 5.0)
            @test istaskdone(download_task)
            @test download_task.result isa RequestError
            @test download_task.result.code == Curl.CURLE_ABORTED_BY_CALLBACK

            # uploads to a server that doesn't read: the upload task waits for
            # input, or for libcurl to take the data it has
            listener = listen(Sockets.localhost, 0)
            port = getsockname(listener)[2]
            clients = TCPSocket[]
            @async try
                while true
                    push!(clients, accept(listener))
                end
            catch
            end
            try
                for body in (UInt8[], zeros(UInt8, 32 * 1024^2))
                    input = Base.BufferStream()
                    write(input, body)
                    interrupt = Base.Event()
                    nclients = length(clients)
                    request_task = @async request("http://127.0.0.1:$port";
                        method="PUT", input, interrupt, throw=false)
                    @test timedwait(() -> length(clients) > nclients, 10) === :ok
                    @test !istaskdone(request_task)
                    notify(interrupt)
                    @test timedwait(() -> istaskdone(request_task), 10) === :ok
                    istaskdone(request_task) &&
                        @test fetch(request_task).code == Curl.CURLE_ABORTED_BY_CALLBACK
                end
            finally
                close(listener)
                foreach(close, clients)
            end
        end

        @testset "interrupt event is left alone" begin
            @testset "reused by sequential requests" begin
                ev = Base.Event()
                for _ in 1:2
                    @test request("$server/get"; output=IOBuffer(), interrupt=ev).status == 200
                end
                @test !ev.set
                # no waiter is left behind on an event that is never set
                @test isempty(ev.notify.waitq)
            end
            @testset "shared by concurrent requests" begin
                ev = Base.Event()
                slow = @async request("$server/delay/10"; output=IOBuffer(), interrupt=ev,
                                      throw=false)
                sleep(0.5)
                @test request("$server/get"; output=IOBuffer(), interrupt=ev).status == 200
                sleep(0.5)
                @test !istaskdone(slow)
                notify(ev)
                @test timedwait(() -> istaskdone(slow), 10) == :ok
                @test fetch(slow) isa RequestError
            end
            @testset "autoreset" begin
                ev = Base.Event(true)
                @test request("$server/get"; output=IOBuffer(), interrupt=ev).status == 200
                slow = @async request("$server/delay/2"; output=IOBuffer(), interrupt=ev, throw=false)
                sleep(0.5)
                notify(ev)
                @test fetch(slow) isa RequestError
                # the signal was taken by the request it interrupted
                @test !ev.set
                @test request("$server/get"; output=IOBuffer(), interrupt=ev).status == 200
            end
        end

        @testset "failing output" begin
            # when one of the request's tasks fails, the others are woken up
            easy = Ref{Curl.Easy}()
            downloader = Downloader()
            downloader.easy_hook = (e, info) -> easy[] = e
            output = IOBuffer()
            close(output)
            @test_throws TaskFailedException request("$server/drip"; output, downloader,
                progress = (_...) -> nothing)
            @test !isopen(easy[].output)
            @test !isopen(easy[].progress)
        end

        @testset "slow output" begin
            # a download pauses rather than queueing the body for an output that
            # falls behind, and resumes as the output catches up
            body = rand(UInt8, 8 * 2^20)
            limit = 2^16
            with_body_server(body) do url
                downloader = Downloader()
                easy = Ref{Curl.Easy}()
                downloader.easy_hook = (e, _) -> (easy[] = e; e.limit = limit)
                received = Ref(0)
                progress(total, now) = (received[] = now)
                paused() = within(() -> until(() -> isassigned(easy) && easy[].paused && !easy[].finished))

                output = GatedOutput()
                task = @async request(url; output, downloader, progress)
                try
                    paused()
                    within(() -> settled(() -> received[]))
                    @test received[] < length(body) ÷ 4
                    @test easy[].queued <= limit + Curl.CURL_MAX_WRITE_SIZE
                finally
                    notify(output.gate)
                end
                @test within(() -> fetch(task)).status == 200
                @test take!(output.io) == body

                # an output slower than the server pauses the download repeatedly
                output = GatedOutput(delay = 0.001)
                notify(output.gate)
                response = within(() -> request(url; output, downloader), 60)
                @test response.status == 200
                @test take!(output.io) == body

                # a paused download can be interrupted
                output = GatedOutput()
                interrupt = Base.Event()
                task = @async request(url; output, downloader, interrupt, throw = false)
                try
                    paused()
                    notify(interrupt)
                    within(() -> until(() -> easy[].finished))
                finally
                    notify(output.gate)
                end
                @test within(() -> fetch(task)) isa RequestError

                # an output failing while the download is paused fails the request
                output = GatedOutput(fail = true)
                task = @async request(url; output, downloader)
                try
                    paused()
                finally
                    notify(output.gate)
                end
                err = within(() -> try fetch(task) catch err err end)
                @test err isa TaskFailedException
                @test err.task.exception.task.exception == ErrorException("output failed")
            end

            # libcurl can't pause a file:// transfer, so its output isn't bounded
            mktemp() do path, io
                data = rand(UInt8, 2^20)
                write(io, data)
                close(io)
                downloader = Downloader()
                downloader.easy_hook = (e, _) -> (e.limit = 2^14)
                @test take!(download("file://$path", IOBuffer(); downloader)) == data
            end
        end

        @testset "slow progress callback" begin
            # a progress callback that can't keep up gets the latest values
            body = rand(UInt8, 2^20)
            with_body_server(body) do url
                downloader = Downloader()
                easy = Ref{Curl.Easy}()
                downloader.easy_hook = (e, _) -> easy[] = e
                gate = Base.Event()
                progress = Tuple{Int,Int}[]
                callback(total, now) = (push!(progress, (total, now)); wait(gate))
                task = @async request(url; output = devnull, downloader, progress = callback)
                try
                    # the first call blocks until the transfer is over
                    within(() -> until(() -> isassigned(easy) && easy[].finished))
                finally
                    notify(gate)
                end
                within(() -> fetch(task))
                @test length(progress) <= 2
                @test progress[end] == (length(body), length(body))
            end
        end

        @testset "failing task during upload" begin
            # an incomplete chunked reply, sent while the upload waits for input,
            # keeps the transfer going
            chunk = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n"
            input = EndlessInput("abc")
            with_upload_server(chunk, ready = () -> input.reading > 0) do url
                # when one of the request's tasks fails, the request ends and
                # stops reading its input
                output = IOBuffer()
                close(output)
                err = within() do
                    try
                        request(url; method="PUT", input, output)
                    catch err
                        err
                    end
                end
                @test err isa TaskFailedException
                @test input_left_alone(input)

                input = EndlessInput("abc")
                failure = ErrorException("progress callback failed")
                err = within() do
                    try
                        # fail while the upload task waits for more input
                        progress = (_...) -> input.reading == 0 || throw(failure)
                        request(url; method="PUT", input, output=IOBuffer(), progress)
                    catch err
                        err
                    end
                end
                @test err isa TaskFailedException
                @test err.task.exception === failure
                @test input_left_alone(input)

                # the request waits for a write in progress
                input = EndlessInput("abc")
                output = BlockingOutput()
                thrown = Ref(false)
                progress = function (_...)
                    output.writing || return
                    thrown[] = true
                    throw(failure)
                end
                task = @async try
                    request(url; method="PUT", input, output, progress, throw=false)
                catch err
                    err
                end
                @test timedwait(() -> thrown[], 20) === :ok
                @test timedwait(() -> istaskdone(task), 1) === :timed_out
                notify(output.release)
                err = within(() -> fetch(task))
                @test err isa TaskFailedException
                @test err.task.exception === failure
                @test input_left_alone(input)
            end
        end

        @testset "reply before end of upload" begin
            # libcurl 8.7.1 only ends a transfer with a paused upload on an early
            # reply if the connection is not kept alive
            reply = "HTTP/1.1 413 Payload Too Large\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            input = EndlessInput("abc")
            with_upload_server(reply, ready = () -> input.reading > 0) do url
                response = within() do
                    request(url; method="PUT", input, throw=false)
                end
                @test response isa Downloads.Response
                @test response.status == 413
                @test input_left_alone(input)

                # also when the request could have been interrupted
                input = EndlessInput("abc")
                response = within() do
                    request(url; method="PUT", input, throw=false, interrupt=Base.Event())
                end
                @test response.status == 413
                @test input_left_alone(input)
            end

            # an interrupt after the transfer has ended has no effect, also
            # while the output is still being written
            reply = "HTTP/1.1 413 Payload Too Large\r\nContent-Length: 1\r\nConnection: close\r\n\r\nx"
            with_upload_server(reply, ready = () -> input.reading > 0) do url
                input = EndlessInput("abc")
                output = BlockingOutput()
                easy = Ref{Curl.Easy}()
                downloader = Downloader()
                downloader.easy_hook = (e, info) -> easy[] = e
                interrupt = Base.Event()
                task = @async request(url; method="PUT", input, output, interrupt,
                    downloader, throw=false)
                @test timedwait(() -> output.writing && easy[].finished, 20) === :ok
                notify(interrupt)
                sleep(0.1)
                notify(output.release)
                response = within(() -> fetch(task))
                @test response isa Downloads.Response
                @test response.status == 413
                @test input_left_alone(input)
            end
        end

        @testset "multi failure during upload" begin
            # the multi fails while the upload waits for input that never ends
            input = EndlessInput("abc")
            with_upload_server("", ready = () -> false) do url
                dl = Downloader()
                task = @async request(url; method="PUT", input, downloader=dl, throw=false)
                @test timedwait(() -> input.reading > 0, 10) === :ok
                lock(dl.multi.lock) do
                    Curl.setopt(dl.multi, Curl.CURLMOPT_SOCKETFUNCTION, @cfunction(
                        failing_multi_socket_callback, Cint,
                        (Ptr{Cvoid}, Curl.curl_socket_t, Cint, Ptr{Cvoid}, Ptr{Cvoid})))
                end
                Base.CoreLogging.with_logger(Test.TestLogger()) do
                    # another transfer's socket reaches the failing callback
                    other = @async request(url; downloader=dl, throw=false)
                    response = within(() -> fetch(task))
                    @test response isa RequestError
                    @test response.code == Curl.CURLE_ABORTED_BY_CALLBACK
                    @test within(() -> fetch(other)) isa RequestError
                end
                @test input_left_alone(input)
            end
        end

        if VERSION >= v"1.15.0-DEV"
            @testset "cancellation of the request's scope" begin
                # how a `^C` arrives on Julia 1.15: the scope the request runs in
                # is cancelled (using the function form of `with`, so that this
                # file loads on older Julia)
                in_scope(f, src) = Base.ScopedValues.with(f,
                    Base.CANCEL_TOKEN => Base.CancellationToken(src))
                released = Ref(false)
                reply = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"
                with_upload_server(reply, ready = () -> released[]) do url
                    for interrupt in (nothing, Base.Event())
                        released[] = false
                        dl = Downloader()
                        src = Base.CancellationTokenSource()
                        # a request outside the cancelled scope, on the same
                        # downloader, is not affected
                        other = @async request(url; downloader = dl)
                        cancelled = @async in_scope(src) do
                            request(url; downloader = dl, interrupt)
                        end
                        @test timedwait(() -> length(dl.multi.easies) == 2, 10) === :ok
                        Base.cancel!(src)
                        @test timedwait(() -> istaskdone(cancelled), 10) === :ok
                        @test cancelled.result isa Base.CancellationRequest
                        # only the other request is still attached
                        @test length(dl.multi.easies) == 1
                        released[] = true
                        @test within(() -> fetch(other)).status == 200
                        @test isempty(dl.multi.easies)
                        # and the downloader keeps working
                        @test within(() -> request(url; downloader = dl)).status == 200
                    end

                    # cancellation outranks a failure of the request's tasks
                    dl = Downloader()
                    src = Base.CancellationTokenSource()
                    gate = Base.Event()
                    waiting = Ref(false)
                    progress = function (dl_total, dl_now)
                        dl_now == 2 || return
                        waiting[] = true
                        wait(gate)
                    end
                    cancelled = @async in_scope(src) do
                        request(url; downloader = dl, output = IOBuffer(), progress)
                    end
                    # the transfer has ended, and teardown waits for the callback
                    @test timedwait(() -> waiting[] && isempty(dl.multi.easies), 10) === :ok
                    Base.cancel!(src)
                    @test timedwait(() -> istaskdone(cancelled), 10) === :ok
                    @test cancelled.result isa Base.CancellationRequest
                end

                # an upload waiting for input, with the multi's lock held by
                # another task when the scope is cancelled
                input = EndlessInput("abc")
                with_upload_server("", ready = () -> false) do url
                    dl = Downloader()
                    src = Base.CancellationTokenSource()
                    cancelled = @async in_scope(src) do
                        request(url; method="PUT", input, downloader = dl)
                    end
                    @test timedwait(() -> input.reading > 0, 10) === :ok
                    release = Base.Event()
                    holder = @async lock(() -> wait(release), dl.multi.lock)
                    @test timedwait(() -> islocked(dl.multi.lock), 10) === :ok
                    Base.cancel!(src)
                    # the request stays in teardown until the lock is released
                    sleep(0.2)
                    @test !istaskdone(cancelled)
                    notify(release)
                    @test timedwait(() -> istaskdone(cancelled), 10) === :ok
                    @test cancelled.result isa Base.CancellationRequest
                    wait(holder)
                    @test isempty(dl.multi.easies)
                    @test input_left_alone(input)
                end

                # resuming a streamed upload makes libcurl replace the socket's
                # watcher from the request's task, and the watcher must not be
                # cancelled with the request's scope
                input = EndlessInput("")
                log = mktemp() do path, io
                    with_upload_server("", ready = () -> false) do url
                        redirect_stderr(io) do
                            src = Base.CancellationTokenSource()
                            cancelled = @async in_scope(src) do
                                request(url; method="PUT", input)
                            end
                            for _ in 1:5
                                write(input.buf, rand(UInt8, 1000))
                                sleep(0.2)
                            end
                            # the upload was resumed
                            @test bytesavailable(input.buf) == 0
                            Base.cancel!(src)
                            @test timedwait(() -> istaskdone(cancelled), 10) === :ok
                            @test cancelled.result isa Base.CancellationRequest
                            sleep(0.5)
                        end
                    end
                    close(io)
                    read(path, String)
                end
                @test !occursin("CancellationRequest", log)
                close(input)
            end
        end

        @testset "progress" begin
            url = "$server/drip"
            progress = []
            dl_funcs = [
                download,
                (url; progress) ->
                    request(url; progress, output=devnull)
            ]
            p_funcs = [
                (prog...) -> push!(progress, prog),
                (total, now) -> push!(progress, (total, now)),
                (total, now, _, _) -> push!(progress, (total, now)),
            ]
            for f in dl_funcs, p in p_funcs
                @testset "request" begin
                    empty!(progress)
                    f(url; progress = p)
                    @test progress[1][1] == 0
                    @test progress[1][2] == 0
                    @test progress[end][1] == 10
                    @test progress[end][2] == 10
                    @test issorted(p[1] for p in progress)
                    @test issorted(p[2] for p in progress)
                end
            end
        end
    end

    save_env = get(ENV, "JULIA_SSL_NO_VERIFY_HOSTS", nothing)
    delete!(ENV, "JULIA_SSL_NO_VERIFY_HOSTS")

    @testset "bad TLS" begin
        badssl = "badssl.julialang.org"
        urls = [
            "https://untrusted-root.$(badssl)"
            "https://wrong.host.$(badssl)"
        ]
        @testset "bad TLS is rejected" for url in urls
            resp = request(url, throw=false)
            @test resp isa RequestError
            @test resp.code == Curl.CURLE_PEER_FAILED_VERIFICATION
        end
        @testset "easy hook work-around" begin
            local url
            easy_hook = (easy, info) -> begin
                # don't verify anything (this disables SNI also)
                Curl.setopt(easy, Curl.CURLOPT_SSL_VERIFYPEER, false)
                Curl.setopt(easy, Curl.CURLOPT_SSL_VERIFYHOST, false)
                @test info.url == url
            end
            # downloader-specific easy hook
            downloader = Downloader()
            downloader.easy_hook = easy_hook
            for outer url in urls
                resp = request(url; downloader, throw=false)
                @test resp isa Response
                resp isa Response && @test resp.status == 200
            end
            # default easy hook
            Downloads.EASY_HOOK[] = easy_hook
            Downloads.DOWNLOADER[] = nothing
            for outer url in urls
                resp = request(url, throw=false)
                @test resp isa Response
                resp isa Response && @test resp.status == 200
            end
            Downloads.DOWNLOADER[] = nothing
            Downloads.EASY_HOOK[] = nothing
        end
        ENV["JULIA_SSL_NO_VERIFY_HOSTS"] = "**.$(badssl)"
        # wrong host *should* still fail, but may not due
        # to libcurl bugs when using non-OpenSSL backends:
        pop!(urls) # <= skip wrong host URL entirely here
        @testset "SSL no verify override" for url in urls
            resp = request(url, throw=false)
            @test resp isa Response
            resp isa Response && @test resp.status == 200
        end
        delete!(ENV, "JULIA_SSL_NO_VERIFY_HOSTS")
    end

    @testset "SNI required" begin
        url = "https://juliahub.com" # anything served by CloudFront
        # secure verified host request
        resp = request(url, throw=false, downloader=Downloader())
        @test resp isa Response
        resp isa Response && @test resp.status == 200
        # insecure unverified host request
        ENV["JULIA_SSL_NO_VERIFY_HOSTS"] = "**"
        resp = request(url, throw=false, downloader=Downloader())
        @test resp isa Response
        resp isa Response && @test resp.status == 200
    end

    if save_env !== nothing
        ENV["JULIA_SSL_NO_VERIFY_HOSTS"] = save_env
    else
        delete!(ENV, "JULIA_SSL_NO_VERIFY_HOSTS")
    end

    @__MODULE__() == Main && @testset "ftp download" begin
        url = "ftp://ftp.gnu.org/gnu/auctex/auctex-13.3.tar.gz"
        # ftp.gnu.org now and then times out or refuses a CI runner's data connection
        # ("425 Security: Bad IP connecting" when it arrives from another NAT address)
        file = retry(Downloads.download; delays = [5, 15],
                     check = (_, err) -> err isa RequestError)(url)
        @test isfile(file)
        @test filesize(file) == 1695608
        head = String(read!(open(file), Vector{UInt8}(undef, 16)))
        @test head == "\x1f\x8b\b\0\0\0\0\0\x02\x03\xec[\xebr\xdb\xc6"
    end

    @testset "grace cleanup" begin
        dl = Downloader(grace=1)
        Downloads.download("$server/drip"; downloader=dl)
        Downloads.download("$server/drip"; downloader=dl)
        @test timedwait(() -> dl.multi.handle == C_NULL, 10) == :ok
        @test request("$server/get"; output=IOBuffer(), downloader=dl).status == 200
    end

    @testset "grace period with transfers" begin
        dl = Downloader(grace=2)
        easy = Curl.Easy()
        @test request("$server/get"; output=IOBuffer(), downloader=dl).status == 200
        multi = dl.multi
        grace = multi.timer
        @test grace !== nothing
        # stand in for an add that didn't replace the grace timer
        lock(multi.lock) do
            Base.preserve_handle(multi)
            push!(multi.easies, easy)
        end
        try
            @test timedwait(() -> @lock(multi.lock, multi.timer !== grace), 5) == :ok
            @test multi.handle != C_NULL
        finally
            lock(multi.lock) do
                # closing the multi would already have dropped the stand-in
                isempty(multi.easies) && return
                empty!(multi.easies)
                Base.unpreserve_handle(multi)
            end
        end
        Curl.done!(easy)
    end

    @testset "grace period after an idle timer request" begin
        # libcurl 8.22 can set or clear its timer during the grace period, e.g. for a
        # connection that is still shutting down; the multi must still be closed
        for timeout in (50, -1)
            dl = Downloader(grace=1)
            @test request("$server/get"; output=IOBuffer(), downloader=dl).status == 200
            multi = dl.multi
            lock(multi.lock) do
                grace = multi.timer
                @test multi.handle != C_NULL && isempty(multi.easies) && grace !== nothing
                multi.timeout = timeout
                Curl.apply_timeout!(multi)
                @test multi.timer !== nothing && multi.timer !== grace
            end
            @test timedwait(() -> @lock(multi.lock, multi.handle == C_NULL), 10) == :ok
        end
    end

    @testset "timer error logging" begin
        done = Base.Event()
        @test_logs (:error, "Error in Timer") begin
            Curl.start_timer(0.0) do _
                try
                    error("boom")
                finally
                    notify(done)
                end
            end
            wait(done)
            timedwait(5) do
                all(istaskdone, @lock Curl.BACKGROUND_TASKS_LOCK copy(Curl.BACKGROUND_TASKS))
            end
        end
    end

    @testset "unwatchable socket" begin
        if Sys.iswindows()
            @test_skip "uses POSIX file descriptors"
        else
            logger = Test.TestLogger()
            dl = Downloader(grace=Inf)
            lock(dl.multi.lock) do
                Curl.init!(dl.multi)
                Curl.setopt(dl.multi, Curl.CURLMOPT_SOCKETFUNCTION, @cfunction(
                    failing_socket_callback, Cint,
                    (Ptr{Cvoid}, Curl.curl_socket_t, Cint, Ptr{Cvoid}, Ptr{Cvoid})))
            end
            dl.easy_hook = (easy, info) -> if contains(info.url, "hide")
                UNWATCHABLE_SOCKET_OF[] = easy.handle
                Curl.setopt(easy, Curl.CURLOPT_FRESH_CONNECT, true)
            end
            Base.CoreLogging.with_logger(logger) do
                sibling = @async request("$server/delay/2"; output=IOBuffer(), downloader=dl)
                sleep(0.5)
                @test !istaskdone(sibling)
                hidden = @async request("$server/get?hide";
                    output=IOBuffer(), downloader=dl, timeout=5, throw=false)
                done = timedwait(() -> istaskdone(sibling) && istaskdone(hidden), 30)
                @test done == :ok
                if done == :ok
                    @test fetch(sibling).status == 200
                    @test fetch(hidden) isa Union{Response, RequestError}
                end
            end
            @test UNWATCHABLE_SOCKET_OF[] == C_NULL
            again = @async request("$server/get"; output=IOBuffer(), downloader=dl)
            @test timedwait(() -> istaskdone(again), 30) == :ok
            istaskdone(again) && @test fetch(again).status == 200
            @test any(rec -> contains(string(rec.message), "cannot watch socket"), logger.logs)
        end
    end

    @testset "request from a libcurl callback" begin
        # libcurl refuses to add a handle from inside one of its callbacks
        dl = Downloader()
        for throw in (false, true)
            nested = Ref{Any}(nothing)
            debug = (type, message) -> if nested[] === nothing
                nested[] = try
                    :returned => request("$server/get"; output=IOBuffer(), downloader=dl, throw)
                catch err
                    :thrown => err
                end
            end
            outer = Base.CoreLogging.with_logger(Test.TestLogger()) do
                @async request("$server/get"; output=IOBuffer(), downloader=dl, debug)
            end
            @test timedwait(() -> istaskdone(outer), 30) == :ok
            istaskdone(outer) || continue
            @test fetch(outer).status == 200
            how, err = nested[]
            @test how == (throw ? :thrown : :returned)
            @test err isa RequestError && err.code == Curl.CURLE_RECURSIVE_API_CALL
        end
        # With every connect permit in use, the nested request must not wait for one:
        # the transfers holding them would give them back under the lock the callback
        # holds. The test takes 15 permits and the outer request the last one.
        for same in (true, false)
            outer_dl = Downloader()
            nested_dl = same ? outer_dl : Downloader()
            full = Ref(false)
            nested = Ref{Any}(nothing)
            debug = (type, message) -> if nested[] === nothing
                full[] = Curl.CONNECT_SEMAPHORE.curr_cnt == 16
                nested[] = request("$server/get"; downloader=nested_dl, throw=false)
            end
            foreach(_ -> Base.acquire(Curl.CONNECT_SEMAPHORE), 1:15)
            outer = try
                task = Base.CoreLogging.with_logger(Test.TestLogger()) do
                    @async request("$server/get"; output=IOBuffer(), downloader=outer_dl, debug)
                end
                @test timedwait(() -> istaskdone(task), 30) == :ok
                task
            finally
                foreach(_ -> Base.release(Curl.CONNECT_SEMAPHORE), 1:15)
            end
            # without the fix, releasing the permits ends the deadlock
            @test timedwait(() -> istaskdone(outer), 30) == :ok
            istaskdone(outer) || continue
            @test full[]
            @test fetch(outer).status == 200
            if same
                @test nested[] isa RequestError &&
                    nested[].code == Curl.CURLE_RECURSIVE_API_CALL
            else
                @test nested[] isa Response && nested[].status == 200
            end
            @test isempty(outer_dl.multi.easies)
        end
        @test isempty(dl.multi.easies)
        @test timedwait(() -> Curl.CONNECT_SEMAPHORE.curr_cnt == 0, 10) == :ok
    end

    @testset "handle bookkeeping" begin
        logger = Test.TestLogger()
        Base.CoreLogging.with_logger(logger) do
            # a failed remove leaves the easy attached, so it must not be freed
            multi, other = Curl.Multi(), Curl.Multi()
            easy = Curl.Easy()
            Curl.set_url(easy, "$server/delay/1")
            @test Curl.add_handle(multi, easy) == Curl.CURLM_OK
            lock(() -> Curl.init!(other), other.lock)
            @test Curl.remove_handle(other, easy) == Curl.CURLM_BAD_EASY_HANDLE
            @test easy.attached && easy in multi.easies && !easy.consem
            # adding an attached easy elsewhere leaves it and its request alone
            @test Curl.add_handle(other, easy) == Curl.CURLM_ADDED_ALREADY
            @test easy.multi === multi && !easy.finished && isempty(other.easies)
            # a failed add ends the request and gives the permit back
            failed = Curl.Easy()
            handle, failed.handle = failed.handle, C_NULL
            @test Curl.add_handle(other, failed) == Curl.CURLM_BAD_EASY_HANDLE
            @test failed.finished && failed.code == Curl.CURLE_FAILED_INIT && !failed.consem
            @test isempty(other.easies)
            failed.handle = handle
            Curl.done!(failed)
            Curl.done!(easy)
            @test easy.handle != C_NULL
            @test Curl.remove_handle(multi, easy) == Curl.CURLM_OK
            @test !easy.attached && isempty(multi.easies)
            Curl.done!(easy)
            @test easy.handle == C_NULL

            # closing the multi detaches its easies, including completed ones
            easies = [Curl.Easy() for _ in 1:2]
            for easy in easies
                Curl.set_url(easy, "file://$(abspath(@__FILE__))")
                @test Curl.add_handle(multi, easy) == Curl.CURLM_OK
            end
            @test timedwait(() -> all(e -> e.code != typemax(Curl.CURLcode), easies), 10) == :ok
            lock(() -> Curl.done!(multi), multi.lock)
            @test isempty(multi.easies)
            for easy in easies
                @test !easy.attached && !easy.consem
                @test Curl.remove_handle(multi, easy) == Curl.CURLM_OK
                # libcurl would refuse this if the easy still pointed at the old multi
                @test Curl.add_handle(other, easy) == Curl.CURLM_OK
                @test Curl.remove_handle(other, easy) == Curl.CURLM_OK
                Curl.done!(easy)
                @test easy.handle == C_NULL
            end
            Curl.done!(other)
        end
        @test timedwait(10) do
            count(rec -> contains(string(rec.message), "curl_multi_remove_handle"),
                logger.logs) == 1
        end == :ok
        @test timedwait(() -> Curl.CONNECT_SEMAPHORE.curr_cnt == 0, 10) == :ok
    end

    @testset "multi failure" begin
        poison!(multi) = lock(multi.lock) do
            Curl.init!(multi)
            Curl.setopt(multi, Curl.CURLMOPT_SOCKETFUNCTION, @cfunction(
                failing_multi_socket_callback, Cint,
                (Ptr{Cvoid}, Curl.curl_socket_t, Cint, Ptr{Cvoid}, Ptr{Cvoid})))
        end
        aborted(r) = r isa RequestError && r.code == Curl.CURLE_ABORTED_BY_CALLBACK
        function bounded(f, timeout = 30)
            t = @async f()
            timedwait(() -> istaskdone(t), timeout) == :ok ? fetch(t) : :timed_out
        end
        dl = Downloader()
        # the poisoned request opens its own connection, so its socket reaches the callback
        dl.easy_hook = (easy, info) -> contains(info.url, "poison") &&
            Curl.setopt(easy, Curl.CURLOPT_FRESH_CONNECT, true)
        logger = Test.TestLogger()
        Base.CoreLogging.with_logger(logger) do
            # requests in flight when the multi fails all end
            bystanders = [@async request("$server/delay/2"; output=IOBuffer(),
                downloader=dl, throw=false) for _ in 1:3]
            @test timedwait(() -> length(dl.multi.easies) == 3, 10) == :ok
            poison!(dl.multi)
            poisoned = @async request("$server/get?poison"; output=IOBuffer(),
                downloader=dl, throw=false)
            tasks = [bystanders; poisoned]
            @test timedwait(() -> all(istaskdone, tasks), 10) == :ok
            # A bystander's socket can trigger teardown before the poisoned request is
            # added. In that case the poisoned request runs on a fresh multi.
            if all(istaskdone, tasks)
                @test all(aborted ∘ fetch, bystanders)
                @test fetch(poisoned) isa Union{Response, RequestError}
            end
            @test isempty(dl.multi.easies)

            # repeated failures leave the Downloader usable and leak no connect permits
            for _ in 1:20
                poison!(dl.multi)
                r = bounded(() -> request("$server/get?poison";
                    output=IOBuffer(), downloader=dl, throw=false))
                @test aborted(r)
                r === :timed_out && break
            end
        end
        # also when libcurl doesn't report the callback's -1 (socket_callback then records
        # it in multi.dead); here the next libcurl call is a removal that succeeds
        multi = Curl.Multi()
        easies = [Curl.Easy() for _ in 1:2]
        for easy in easies
            Curl.set_url(easy, "$server/delay/2")
            @test Curl.add_handle(multi, easy) == Curl.CURLM_OK
        end
        lock(multi.lock) do
            multi.dead = true
            Curl.cancel!(multi, easies[1])
            @test easies[2].finished && easies[2].code == Curl.CURLE_ABORTED_BY_CALLBACK
            @test multi.handle == C_NULL && !multi.dead && isempty(multi.easies)
        end
        foreach(Curl.done!, easies)

        @test bounded(() -> request("$server/get"; output=IOBuffer(),
            downloader=dl)) isa Response
        @test bounded(() -> request("$server/get"; output=IOBuffer(),
            downloader=Downloader())) isa Response
        @test timedwait(() -> Curl.CONNECT_SEMAPHORE.curr_cnt == 0, 10) == :ok
    end

    @testset "exit waits for multi lock" begin
        script = """
        using Downloads, Downloads.Curl
        multi = Downloads.Downloader().multi
        held = Base.Event()
        Threads.@spawn lock(multi.lock) do
            Curl.init!(multi)
            notify(held)
            sleep(0.5)
            multi.handle == C_NULL || Core.println("handle alive")
        end
        wait(held)
        exit()
        """
        cmd = `$(julia_cmd()) -e $script`
        @test readchomp(cmd) == "handle alive"
    end

    @testset "lazy libcurl initialization" begin
        # whichever handle comes first initializes libcurl
        for first_use in ("Curl.Easy()", "Curl.init!(Curl.Multi())")
            script = """
            using Downloads, Downloads.Curl
            # a libcurl bundled with Julia (macOS system frameworks load their own, and
            # Julia may be built with the system's)
            bundled_curl() = any(Base.Libc.Libdl.dllist()) do path
                startswith(path, dirname(Sys.BINDIR)) && contains(path, "libcurl")
            end
            initialized() = Curl.CURL_STATE.version_info != C_NULL
            # Julia 1.14 made the stdlib JLLs lazy libraries; before, LibCURL_jll loads
            # libcurl, and Julia 1.10 has Downloads in its system image
            @assert !initialized()
            @assert !bundled_curl() || VERSION < v"1.14.0-DEV"
            $first_use
            @assert initialized()
            @assert Curl.LIBCURL_VERSION_NUM[] ==
                unsafe_load(Curl.curl_version_info(Curl.CURLVERSION_NOW)).version_num
            """
            cmd = `$(julia_cmd()) -e $script`
            @test success(pipeline(cmd, stdout=stdout, stderr=stderr))
        end
    end

    @testset "download while precompiling" begin
        # Neither Downloads' own precompile workload nor a package that downloads at
        # precompile time may leave something open that holds up the precompile process
        # (Julia 1.10 waits for open timers) or breaks loading the package image (#224).
        mktempdir() do dir
            mkdir(joinpath(dir, "Downloads"))
            for file in ("src", "Project.toml")
                cp(joinpath(pkgdir(Downloads), file), joinpath(dir, "Downloads", file))
            end
            name = "DownloadsAtPrecompile"
            mkpath(joinpath(dir, name, "src"))
            write(joinpath(dir, name, "Project.toml"), """
                name = "$name"
                uuid = "0c0b4b8e-38a5-4f63-a4c8-2c1a1fe7a224"

                [deps]
                Downloads = "$(Base.PkgId(Downloads).uuid)"
                """)
            write(joinpath(dir, name, "src", "$name.jl"), """
                module $name
                using Downloads
                const DATA = read(Downloads.download("file://" * @__FILE__), String)
                # computed while precompiling, which must not keep the multi open
                const CLOSED = let downloader = Downloader()
                    Downloads.download("file://" * @__FILE__; downloader)
                    multi = downloader.multi
                    multi.handle == C_NULL && multi.timer === nothing
                end
                # used after loading, and closed at exit or by the finalizer
                const D = Downloader(grace=Inf)
                const E = Downloader(grace=Inf)
                end
                """)
            script = """
                atexit(() -> print(" ", $name.D.multi.handle == C_NULL))
                using $name
                for downloader in ($name.D, $name.E)
                    $name.Downloads.download("file://" * pathof($name); downloader)
                end
                opened = $name.D.multi.handle != C_NULL && $name.E.multi.handle != C_NULL
                finalize($name.E.multi)
                print(occursin("module", $name.DATA) && $name.CLOSED && opened &&
                      $name.E.multi.handle == C_NULL)
                """
            sep = Sys.iswindows() ? ';' : ':'
            cmd = `$(Base.julia_cmd()) --startup-file=no --compiled-modules=yes -e $script`
            cmd = addenv(cmd,
                         "JULIA_LOAD_PATH" => join([dir, "@stdlib"], sep),
                         "JULIA_DEPOT_PATH" => join([joinpath(dir, "depot"); DEPOT_PATH], sep))
            output = IOBuffer()
            proc = run(pipeline(ignorestatus(cmd), stdout=output, stderr=output))
            output = String(take!(output))
            @test success(proc)
            @test endswith(output, "true true")
            @test !occursin(r"waiting for"i, output)
        end
    end

    @testset "Input body size" begin
        # Test mechanism to detect the body size from the request(; input) argument
        @test Downloads.arg_read_size(@__FILE__) == filesize(@__FILE__)
        @test Downloads.arg_read_size(IOBuffer("αa")) == 3
        @test Downloads.arg_read_size(IOBuffer(codeunits("αa"))) == 3  # Issue #142
        @test Downloads.arg_read_size(devnull) == 0
        @test Downloads.content_length(["Accept"=>"*/*",]) === nothing
        @test Downloads.content_length(["Accept"=>"*/*", "Content-Length"=>"100"]) == 100
    end

    @testset "callback and stream specialization" begin
        # Run in a fresh process so reflection or earlier tests don't add unspecialized
        # specializations. Protects --trim compatibility across Downloads and Curl.
        script = raw"""
        using Downloads, Downloads.Curl

        url = "file://" * pathof(Downloads)
        progress(t, n) = nothing
        debug(k, m) = nothing
        hook(e) = nothing
        function exercise(url::String)
            d = Downloads.Downloader()
            Downloads.download(url; downloader=d)
            Downloads.download(url, IOBuffer(); downloader=d, progress, debug, easy_hook=hook)
            Downloads.request(url; output=IOBuffer(), interrupt=Base.Event(), downloader=d,
                              progress, debug, easy_hook=hook)
            io = IOBuffer("abc")
            seeker = offset -> seek(io, Int(offset))
            Curl.with_handle(Curl.Easy()) do easy
                Curl.set_seeker(seeker, easy)
            end
            return seeker
        end
        seeker = exercise(url)

        function module_methods(mod)
            ms = Set{Method}()
            w = Base.get_world_counter()
            for name in names(mod; all=true)
                isdefined(mod, name) || continue
                val = getfield(mod, name)
                T = val isa Function ? typeof(val) : (val isa Type ? val : continue)
                for match in Base._methods_by_ftype(Tuple{T, Vararg{Any}}, -1, w)
                    m = match.method
                    m.module === mod && push!(ms, m)
                end
            end
            return ms
        end

        unspecialized = Any[]
        for mod in (Downloads, Curl), m in module_methods(mod), mi in Base.specializations(m)
            mi === nothing && continue
            ps = Base.unwrap_unionall(mi.specTypes).parameters
            if any(p -> p === Function || p === IO, ps[2:end])
                push!(unspecialized, mi.specTypes)
            end
        end
        isempty(unspecialized) || error("unspecialized callbacks/streams: $unspecialized")

        function dynamic_calls(ci::Core.CodeInfo)
            bad = Any[]
            n = length(ci.code)
            for (i, stmt) in enumerate(ci.code)
                stmt isa Expr && stmt.head === :call || continue
                ci.ssavaluetypes[i] === Union{} && continue
                # Julia 1.10 leaves statements in throw blocks (before `unreachable`) unoptimized
                in_throw = false
                for j in (i + 1):n
                    s = ci.code[j]
                    if s isa Core.ReturnNode && !isdefined(s, :val)
                        in_throw = true
                        break
                    elseif s isa Core.GotoNode || s isa Core.GotoIfNot || s isa Core.ReturnNode
                        break
                    end
                end
                in_throw && continue
                c = stmt.args[1]
                v = if isdefined(Core, :BindingPartition) && c isa Core.BindingPartition
                    c.restriction
                elseif c isa GlobalRef && isdefined(c.mod, c.name)
                    getfield(c.mod, c.name)
                elseif c isa QuoteNode
                    c.value
                else
                    c
                end
                (v isa Core.Builtin || v isa Core.IntrinsicFunction) && continue
                (v === Base.invokelatest || v === Base.CoreLogging.invokelatest) && continue
                (v === Base.CoreLogging.handle_message ||
                 v === Base.CoreLogging.shouldlog ||
                 v === Base.CoreLogging.logging_error) && continue
                push!(bad, stmt)
            end
            return bad
        end

        for (f, tt) in (
            (Curl.status_ok, Tuple{String, Int}),
            (Curl.seek_callback, Tuple{Base.RefValue{typeof(seeker)}, Curl.curl_off_t, Cint}),
            (Curl.debug_callback, Tuple{Ptr{Cvoid}, Curl.curl_infotype, Ptr{Cchar}, Csize_t, Base.RefValue{typeof(debug)}}),
        )
            ci = first(code_typed(f, tt))[1]
            bad = dynamic_calls(ci)
            isempty(bad) || error("dynamic calls in $f$tt: $bad")
        end

        for fn in (Downloads.perform_request!, Downloads.finish_request!)
            for m in methods(fn), mi in Base.specializations(m)
                mi === nothing && continue
                res = Base.code_typed_by_type(mi.specTypes)
                isempty(res) && continue
                bad = dynamic_calls(res[1][1])
                isempty(bad) || error("dynamic calls in $(mi.specTypes): $bad")
            end
        end
        """
        cmd = `$(julia_cmd()) -e $script`
        @test success(pipeline(cmd, stdout=stdout, stderr=stderr))
    end
end

Downloads.DOWNLOADER[] = nothing
GC.gc(true)
