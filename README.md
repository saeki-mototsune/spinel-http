# spinel-http

An HTTP/1.1 and HTTP/2 server library for
[Spinel](https://github.com/matz/spinel) (module `SpinelHttp`). It was extracted from a web framework but has no
framework concepts: you give it a handler, it parses requests, calls the
handler and writes the response. It also offers query and parameter parsing,
cookies and server-sent events.

## Hello world

Add the library to your `spin.toml`:

```toml
[dependencies]
spinel-http = { git = "https://github.com/saeki-mototsune/spinel-http", ref = "v0.4.0" }
```

`bin/hello.rb` (also built and checked in CI as `examples/hello`):

```ruby
require "spinel-http"

# Answers every request with "hello".
class Hello < SpinelHttp::HttpHandler
  def call(request)
    response = SpinelHttp::Response.new
    response.content_type = "text/plain"
    response.body = "hello"
    response
  end
end

port = (ENV["PORT"] || "8080").to_i
server = SpinelHttp::Server.new(Hello.new, port: port)
# TERM (systemd, docker stop) and Ctrl-C stop the server: it stops
# accepting, answers the requests in flight, and run returns.
trap("TERM") { server.request_stop }
trap("INT") { server.request_stop }
server.run
```

```
$ spin build && PORT=8080 build/bin/hello &
$ curl http://127.0.0.1:8080/
hello
```

`server.run` binds (raising `SpinelHttp::PortInUse` when it cannot), serves,
and returns once a stop was requested and the open connections have drained.
`request_stop` only sets a flag, which is what a signal handler may do.
Requests being processed get their response with `Connection: close`, idle
keep-alive connections are closed, and `run` waits at most `drain_timeout`
seconds (10 by default; keep it below your process manager's stop timeout).
`server.start` and `server.wait` are the two halves of `run`, and
`server.stop` stops and drains from ordinary code.

## Optional requires

`require "spinel-http"` loads the server and what it serves with. Four
features are separate requires, so a program that does not need them does
not pay for them:

- `require "spinel-http/multipart"`: multipart/form-data parsing. Without
  it, a handler that reads a multipart form gets a 415.
- `require "spinel-http/gzip"`: gzip request bodies. It links zlib, so the
  zlib headers must be installed. Without it, a handler that reads a gzip
  body with `request.decoded_body` gets a 400.
- `require "spinel-http/cookies"`: `SpinelHttp::Cookies`.
- `require "spinel-http/sse"`: `SpinelHttp::SSE`, server-sent events.

## Behind a reverse proxy

Put a reverse proxy (nginx, Caddy, a load balancer) in front of the server
on the internet. The server has no limit on the number of connections and
no deadline for a whole request (see Timeouts), so a proxy that buffers
requests and enforces its own timeouts is what protects it from slow
clients.

Behind a proxy, `request.remote_addr` is the proxy's address. To have
`request.client_ip` answer the client's, tell the layer which peers are
proxies, once at boot:

```ruby
SpinelHttp::Request.trusted_proxy = true                     # a proxy on this host (loopback)
SpinelHttp::Request.trusted_proxies = ["172.16.0.0/12"]      # proxies elsewhere: addresses or CIDRs
```

A connection from a trusted peer has its client taken from the last hop of
`X-Forwarded-For`, which is the one the proxy appended; earlier hops are
whatever the client wrote and are never used. Any other connection's
`client_ip` is its peer address, whatever headers it sends. `request.base_url`
answers `https://<host>` only when a trusted peer sends
`X-Forwarded-Proto: https`. `request.loopback?` never reads the headers. Both
settings are off until set.

## HTTP/2

The server also speaks HTTP/2 (RFC 9113) over cleartext TCP, on the same
port: a connection whose first bytes are the HTTP/2 connection preface is
served as HTTP/2 ("h2c with prior knowledge"), any other as HTTP/1.1.
That is what a reverse proxy configured for an h2c upstream sends (Envoy,
HAProxy's `proto h2`, Caddy's `versions h2c`), and what
`curl --http2-prior-knowledge` sends:

```
$ curl --http2-prior-knowledge http://127.0.0.1:8080/
hello
```

There is no TLS in the server, so a browser, which speaks HTTP/2 only over
TLS, still reaches it over HTTP/1.1, or over HTTP/2 through the proxy in
front. The `Upgrade: h2c` handshake of RFC 7540 (removed in RFC 9113) is not
offered. `Server.new(..., http2: false)` turns HTTP/2 off: the preface is
then answered 400, as by an HTTP/1.1-only server.

A handler sees the same Request and Response. Over HTTP/2:

- `request.http_version` is `"HTTP/2"`, the `Host` header is taken from
  `:authority` when the request has none, and several `cookie` fields are
  joined with `; ` into one.
- Response header names are sent lowercased, `Connection`, `Keep-Alive`,
  `Transfer-Encoding` and `Upgrade` are left out, and each cookie is its
  own `set-cookie` field.
- A streaming response (`body_writer`, SSE) is sent as DATA frames and ends
  its stream, not the connection. `Sink#socket` is the connection's socket,
  shared by every stream: do not write to it. An upgrade (`upgrade!`, a
  101) cannot be answered over HTTP/2 and becomes a 500.
- The streams of one connection are answered one at a time, on the
  connection's thread, in the order their requests became whole; frames
  that arrive meanwhile are read and acted on. A slow handler or a
  long-lived stream (SSE) holds back the other requests on its connection,
  not those on other connections.

Requests that break the protocol's rules for a request (an upper-case or
connection-specific header name, a missing pseudo-header, a body that does
not match its `content-length`) are reset with `PROTOCOL_ERROR`; frames
that break the protocol end the connection with GOAWAY.

## Errors and status codes

The server answers these itself and closes the connection:

| Status | When |
| --- | --- |
| 400 | A malformed request line or header line, a header name that is not a token, CR, LF or NUL in the head, a head over `max_head_bytes`, or an invalid or duplicated Content-Length. |
| 411 | Any Transfer-Encoding: chunked request bodies are not supported. |
| 413 | A Content-Length over `max_body_bytes`, or over the path's limit in `body_limits`. The body is not read. |
| 408 | A head not whole within `head_timeout` of its first byte, or a body not whole within `body_timeout` of the head. |
| 503 | A connection accepted while `max_connections` are open. It is closed at once; the warning is logged once until a slot frees. |

An exception that escapes your handler's `call` is answered by the
server, and the connection stays open:

| Status | Exception |
| --- | --- |
| 400 | `SpinelHttp::QueryInvalid` and its subclasses: parameters past Query's limits or not valid UTF-8, a multipart body past its limits, a body that cannot be decoded or is over `decoded_body`'s limit. Logged at info. |
| 415 | `SpinelHttp::UnsupportedMediaType`: a multipart form read when `spinel-http/multipart` is not required. |
| 500 | Anything else. Logged at error as `Class: message`. |

These come from the readers, so a handler that never reads the query, the
form or the body never raises them. To answer an error your own way, rescue
it inside `call`. To have one of your own exception classes answered 400,
register its full name at boot:

```ruby
require "spinel-http/extra_faults"
SpinelHttp::ClientError.extra_faults = SpinelHttp::ClientError.extra_faults + ["MyApp::BadInput"]
```

`SpinelHttp::ClientError.status_for(e)` answers 400, 415 or 500 for an
exception, for an error page of your own. The server logs through the
`logger:` you pass to `Server.new`, an `SpinelHttp::HttpLog` subclass; the
default writes `level: message` lines to standard error.

Over HTTP/2 the server answers 400, 413 and 408 on the stream instead, and
the connection stays: 400 for a header list over `max_head_bytes`, 413 for
a `content-length` or a body over its limit (`max_body_bytes`, `body_limits`), 408 for a body not
whole within `body_timeout`. A stream past `max_streams` is refused with
`REFUSED_STREAM`.

Known deviations from RFC 9112 and RFC 9110: an HTTP/1.1 request without a
Host header is served (check Host in your handler if you rely on it), and
`base_url` uses Host as sent; an oversized head is a 400, not a 431; a
decoded body over its limit is a 400, not a 413.

## Limits

| Limit | Default | Set with |
| --- | --- | --- |
| Request head | 64 KiB | `Server.new(..., max_head_bytes:)` |
| Request body, as sent | 10 MiB | `Server.new(..., max_body_bytes:)` |
| The same, under a path | as `max_body_bytes` | `Server.new(..., body_limits:)` |
| Decoded (gunzipped) body | 10 MiB | `request.decoded_body(limit)` |
| One uploaded file | 5 MiB | `SpinelHttp::Multipart.configure(max_upload_bytes, max_parts)` |
| Parts in one multipart body | 128 | the same call |
| Query and form parameters | 4096 pairs, 32 levels of nesting | fixed |
| Streams open on one HTTP/2 connection | 100 | `Server.new(..., max_streams:)` |

Over HTTP/2, `max_head_bytes` bounds a header block both as sent (HPACK
compressed: past it the connection ends, since the block cannot be skipped)
and decoded (a 400), and is advertised as `SETTINGS_MAX_HEADER_LIST_SIZE`.
`max_body_bytes`, or the path's entry in `body_limits`, bounds each
request's body. The server reopens the flow-control window as soon as it has
read the bytes, so concurrent uploads on one connection do not wait for each
other; the bodies one connection holds for requests waiting their turn can
therefore reach `max_streams` times the largest of these limits (about 1 GiB
with the defaults). Lower `max_streams` or the limit where that is too much
memory for one client.

`body_limits:` gives some paths a limit of their own, lower or higher than
`max_body_bytes`:

```ruby
SpinelHttp::Server.new(handler, max_body_bytes: 1_048_576,
                                body_limits: { "/webhooks" => 8_192, "/uploads" => 52_428_800 })
```

An entry holds for its path and everything below it, never for `/webhooksy`;
a final `/` changes nothing, and the longest entry that matches wins. The
request's path is compared as `request.path_segments` reads it
(percent-decoded, empty segments dropped). A path that is not valid UTF-8 has
`max_body_bytes`.

Where a path has more than one reading, the lowest limit of them applies, so
that no spelling reaches a handler past its limit, whatever the router makes
of it:

- An encoded slash is read as part of its segment and as a separator (a
  catch-all route may join the segments again), so `/webhooks%2Fstripe` has
  no more than the limit of `/webhooks/stripe`. In such a path every entry
  above it counts, not only the longest: with a low `/files` and a high
  `/files/big`, `/files/big/a%2Fb` has the low limit.
- The last segment is read with its extension and without.
  `/webhooks.json` has the low limit of `/webhooks`, but `/uploads.json`
  does not have the high one of `/uploads`. Give it its own entry,
  `"/uploads.json"`, where clients send bodies there; an entry that names the
  extension holds for that spelling alone.

An entry that does not start with `/` or is `/` alone, and two entries for
one path (`/a` and `/a/`), raise `ArgumentError`. The limit goes by the path, not
by the handler, since the server decides it before it reads the body and
calls the handler.

`Multipart.configure` and the `trusted_proxy` settings are module-level:
call them once at boot, before the server starts.

## Timeouts

| Timeout | Default | What it bounds |
| --- | --- | --- |
| `read_timeout:` | 15 s | each wait for more bytes of a request, and an idle keep-alive connection |
| `head_timeout:` | 30 s | the whole request head, from its first byte |
| `body_timeout:` | 120 s | the whole request body, from the end of the head |
| `stream_write_timeout:` | 15 s | each write of a streamed response to a client that does not read |
| `drain_timeout:` | 10 s | the wait for requests in flight once a stop is requested |

`read_timeout` limits each read; `head_timeout` and `body_timeout` limit
the whole head and body, so a client that sends one byte every few seconds
(slowloris) gets 408 once either is over, however steadily it sends. Raise
`body_timeout` if your clients upload `max_body_bytes` over slow links.
`max_connections:` (default 1024) caps the connections open at once, each a
thread; one more is answered 503 and closed. Keep it below the process's
descriptor limit (`ulimit -n`). These bound what one client can hold, not a
flood of many: put a proxy in front of a server exposed to the internet.

Over HTTP/2, `read_timeout` is the wait of an idle connection (then
GOAWAY) and of each read, `head_timeout` bounds each frame and each header
block with its CONTINUATION frames, `body_timeout` bounds each stream's
body from its HEADERS (a 408 on that stream), and `stream_write_timeout`
bounds each write and the wait for a client to open its flow-control
window.

## One method name, one return type

Spinel infers types for the whole program at once, and two methods with the
same name but different return types can miscompile it (NOTES.md rule 6).
That holds for your program too: your methods share one namespace with the
layer's. Give a method of yours that shares a name with one of the layer's
the same return type, or pick a distinctive name. To list the layer's
method names:

```
grep -rhoE 'def (self\.)?[a-z0-9_]+[?!=]?' spinel-http/ | sed -E 's/def (self\.)?//' | sort -u
```

## API

The classes and methods tagged `@api public` in the source are the stable
surface; those tagged `@api private`, or not tagged, may change in any
release.

## Compilers

Upstream Spinel 2026.10.25 (matz/spinel) and the saeki-mototsune/spinel
fork 2026.11.23.7035. CI builds and tests with both. An older Spinel
(such as 2026.09.12) does not build it: `spin test` fails in server.rb
and response.rb.

## Tests

```
script/check-standalone   # nothing outside spinel-http/ is required; VERSION matches spin.toml
spin test                 # the test programs, compared with test/*.expected
```

To run them under upstream Spinel as CI's `upstream` job does, build it once:

```
tag=2026.10.25
up=$HOME/.spinel-upstream/$tag
src=$(mktemp -d)
git clone -q --depth 1 --branch "$tag" https://github.com/matz/spinel "$src"
(cd "$src" && make deps && make -j"$(nproc)" && make install PREFIX="$up")
```

Then put it first on `PATH`, in an export of the tree outside the checkout,
so the two compilers do not share `build/` (commit first: the export is of
`HEAD`):

```
dir=$(mktemp -d)
git archive HEAD | tar -x -C "$dir"
cd "$dir"
PATH=$HOME/.spinel-upstream/2026.10.25/bin:$PATH script/check-standalone
PATH=$HOME/.spinel-upstream/2026.10.25/bin:$PATH spin test
```

## Notes

NOTES.md lists the rules the code follows to compile and run correctly
under Spinel, each with the reason for it. CHANGELOG.md lists the releases.

## License

MIT, see LICENSE.
