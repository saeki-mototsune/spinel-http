# SpinelHttp::Server end to end: a real TCPServer on an ephemeral port, driven
# by TCPSockets from the main thread. Only status lines, headers and bodies are
# printed or compared, never the port.
require "socket"
require "stringio"
require "spinel-http/server"
require_relative "support/check"
require_relative "support/log_capture"

# Dispatches on the path by hand, so a failure here is the server's.
class ServerTestApp < SpinelHttp::HttpHandler
  def call(req)
    res = SpinelHttp::Response.new
    case req.path
    when "/hello"
      res.content_type = "text/plain"
      res.body = "hi"
    when "/echo"
      res.content_type = req.content_type
      res.body = req.body
    when "/boom"
      raise "kaboom"
    when "/reject"
      # what Query.parse raises past its limits
      raise SpinelHttp::QueryTooDeep, "nested too deeply (limit 32)"
    when "/json"
      # a StandardError: Server#handle's `rescue StandardError` must catch it
      # (it once did not under Spinel)
      raise JSON::ParserError, "unexpected token"
    when "/deep"
      # JSON::NestingError: what JSON.generate raises past 100 levels, which
      # a parsed document can reach (JSON.parse accepts 200). Server#handle's
      # `rescue StandardError` must catch it too.
      res.content_type = "application/json"
      res.body = JSON.generate(ServerTestApp.deep(150))
    when "/inject"
      # past set_header's CR/LF check, straight into the Hash
      res.headers["X-Bad"] = "a\r\nInjected: yes"
      res.body = "never sent"
    when "/inject_cookie"
      res.cookies << "a=b\r\nInjected: yes"
      res.body = "never sent"
    when "/inject_name"
      # a header name with LF, past set_header's check: the log line names
      # it quoted, so it cannot start a forged line
      res.headers["X-Bad\nForged: log line"] = "v"
      res.body = "never sent"
    when "/slow"
      $slow_started = true
      sleep 1
      res.content_type = "text/plain"
      res.body = "slow done"
    else
      res.status = 404
      res.body = "Not Found"
    end
    res
  end
end

# An Array nested n levels deep, for /deep.
def ServerTestApp.deep(n)
  outer = []
  cur = outer
  i = 0
  while i < n
    inner = []
    cur << inner
    cur = inner
    i += 1
  end
  outer
end

# A second handler, answering "bare <path>", so a test can tell which of
# two servers answered.
class BareHandler < SpinelHttp::HttpHandler
  def call(request)
    raise "bare boom" if request.path == "/boom"

    response = SpinelHttp::Response.new
    response.content_type = "text/plain"
    response.body = "bare " + request.path
    response
  end
end

# What the test client read off the wire for one response.
class RawResponse
  attr_reader :status_line, :head, :body

  def initialize(status_line, head, body)
    @status_line = status_line
    @head = head
    @body = body
  end

  def header(name)
    wanted = name.downcase + ":"
    @head.split("\r\n").each do |line|
      return line[wanted.size, line.size - wanted.size].strip if line.downcase.start_with?(wanted)
    end
    ""
  end
end

# The main thread shares the scheduler with the server, so the client obeys
# the same rule as the server: wait_readable before every readpartial.
class RawClient
  def initialize(port, host = "127.0.0.1")
    @sock = TCPSocket.new(host, port)
    @buf = +""
  end

  def send_raw(bytes)
    @sock.write(bytes)
  end

  def get(path, extra = "")
    send_raw("GET #{path} HTTP/1.1\r\nHost: test\r\n#{extra}\r\n")
    read_response(false)
  end

  # Byte offsets throughout: bodies may be multibyte UTF-8.
  def read_response(head_only)
    idx = @buf.byteindex("\r\n\r\n")
    while idx.nil?
      fill!
      idx = @buf.byteindex("\r\n\r\n")
    end
    head = @buf.byteslice(0, idx)
    @buf = @buf.byteslice(idx + 4, @buf.bytesize - idx - 4)
    res = RawResponse.new(head.split("\r\n")[0], head, "")
    length = head_only ? 0 : res.header("content-length").to_i
    fill! while @buf.bytesize < length
    body = @buf.byteslice(0, length)
    @buf = @buf.byteslice(length, @buf.bytesize - length)
    RawResponse.new(res.status_line, head, body)
  end

  # Everything the server sends until it closes the connection.
  def read_to_close
    loop do
      break if @sock.wait_readable(5).nil?

      begin
        @buf << @sock.readpartial(16384)
      rescue EOFError, Errno::ECONNRESET
        break
      end
    end
    @buf
  end

  # True once the server has closed its end (EOF with nothing left to read).
  def closed_by_server?
    return false unless @buf.empty?
    return false if @sock.wait_readable(5).nil?

    @sock.readpartial(4096)
    false
  rescue EOFError, Errno::ECONNRESET
    true
  end

  # True when nothing (not even EOF) arrives within `seconds`.
  def silent_for?(seconds)
    @buf.empty? && @sock.wait_readable(seconds).nil?
  end

  def close
    @sock.close unless @sock.closed?
  end

  private

  def fill!
    raise IOError, "timed out waiting for the server" if @sock.wait_readable(5).nil?

    @buf << @sock.readpartial(16384)
  end
end

# Set by /slow once the app has the request, so a test can stop the server
# while that request is in flight.
$slow_started = false

# Fails the first accept with EMFILE, as when descriptors run out, then
# accepts normally: the accept loop must log it and keep going.
$accept_failures = 1

class FlakyAcceptServer < SpinelHttp::Server
  private

  def accept_client(listener)
    if $accept_failures > 0
      $accept_failures -= 1
      raise Errno::EMFILE, "Too many open files"
    end
    super
  end
end

# The TERM trap landing between the accept loop's check of the stop flag
# and its accept: the connection accepted is one the stopping server took
# in, so its first request must be answered, not the socket closed unread
# (a reset for the client). With $hold_accept the first accept also waits
# until the test has queued a second connection behind it, which is then
# in the listener's queue when the loop sees the stop.
$hold_accept = false
$accept_held = false
$second_queued = false

class StopOnAcceptServer < SpinelHttp::Server
  private

  def accept_client(listener)
    sock = super
    request_stop
    if $hold_accept
      $hold_accept = false
      $accept_held = true
      sleep 0.01 until $second_queued
    end
    sock
  end
end

# The first accept requests the stop and waits, as StopOnAcceptServer's
# with $hold_accept, until the test has queued a second connection; then
# the first accept of the sweep that follows fails with ECONNABORTED (a
# queued client that reset before it was taken, as BSD and macOS report
# it) without taking anything, and the second connection is still queued
# behind it.
$sweep_aborts = 0

class AbortInSweepServer < SpinelHttp::Server
  private

  def accept_client(listener)
    if $accept_held && $sweep_aborts > 0
      $sweep_aborts -= 1
      raise Errno::ECONNABORTED, "Software caused connection abort"
    end
    sock = super
    request_stop
    unless $accept_held
      $accept_held = true
      sleep 0.01 until $second_queued
    end
    sock
  end
end

# ---- streams, upgrades, the stream-failure hook and log contexts ----

# A log context with a name, and the name a line is written under ("-" for
# none). The base's stub keeps the call static (NOTES.md rule 13).
class SpinelHttp::HttpLogContext
  def context_tag
    "-"
  end
end

class TagContext < SpinelHttp::HttpLogContext
  def initialize(tag)
    @tag = tag
  end

  def context_tag
    @tag
  end
end

# The thread's log context in one slot: the tests send one request at a
# time, so one slot stands for the connection thread's. Installed at load,
# before any server thread starts.
class SlotSwitch < SpinelHttp::HttpLogSwitch
  def initialize
    @current = SpinelHttp::HttpLogContext::NONE
  end

  def current_context
    @current
  end

  def swap_context(ctx)
    old = @current
    @current = ctx
    old
  end
end

SpinelHttp::HttpLogSwitch.installed_switch = SlotSwitch.new

# An HttpLog writing "<LEVEL> [<context>] <message>" lines, the context
# being the one current when the line is logged.
class ContextLog < SpinelHttp::HttpLog
  def initialize(io)
    @io = io
  end

  def info(msg) = write_tagged("INFO", msg)
  def warn(msg) = write_tagged("WARN", msg)
  def error(msg) = write_tagged("ERROR", msg)

  def write_tagged(level, msg)
    tag = SpinelHttp::HttpLogSwitch.installed_switch.current_context.context_tag
    @io.write("#{level} [#{tag}] #{msg}\n")
    nil
  end
end

# What the installed StreamFailure was told, one "<class>: <message>
# [<context>]" line per failure.
$stream_failures = Array.new(0) { "" }

class RecordingFailure < SpinelHttp::StreamFailure
  def stream_failed(error)
    tag = SpinelHttp::HttpLogSwitch.installed_switch.current_context.context_tag
    $stream_failures << "#{error.class.name}: #{error.message} [#{tag}]"
    nil
  end
end

SpinelHttp.stream_failure = RecordingFailure.new

$stream_log = StringIO.new
$stream_logger = ContextLog.new($stream_log)

# A streamed body that logs a line while it is written, then writes
# "streamed" in two chunks or raises.
class LoggingWriter < SpinelHttp::BodyWriter
  def initialize(fail)
    @fail = fail
  end

  def write_body(sink)
    $stream_logger.info("streaming")
    raise "stream broke" if @fail

    sink.write("stream")
    sink.write("")
    sink.write("ed")
    nil
  end
end

class BrokenUpgrade < SpinelHttp::BodyWriter
  def write_body(sink)
    raise ArgumentError, "upgrade broke"
  end
end

# A streamed body whose client went away: it raises what a write or read
# on a closed peer raises (0 EPIPE, 1 ECONNRESET, 2 EOFError, 3 IOError),
# which is logged and not reported.
class GoneWriter < SpinelHttp::BodyWriter
  def initialize(which)
    @which = which
  end

  def write_body(sink)
    raise Errno::EPIPE, "gone" if @which == "0"
    raise Errno::ECONNRESET, "gone" if @which == "1"
    raise EOFError, "gone" if @which == "2"

    raise IOError, "gone"
  end
end

# The handler of the stream server. Each request gets the context
# "req-<path>" and, for /id/..., the request id "id-<rest>", as a
# request-id middleware would give them; the context is current while the
# handler runs and the thread's own is back when it returns or raises, as
# such a middleware leaves it (save, work, restore in `ensure`: NOTES.md
# rule 16).
class StreamApp < SpinelHttp::HttpHandler
  def call(req)
    ctx = TagContext.new("req-#{req.path}")
    req.log_context = ctx
    req.request_id = "id-#{req.path.byteslice(4, req.path.bytesize - 4)}" if req.path.start_with?("/id/")
    saved = SpinelHttp::HttpLogSwitch.installed_switch.swap_context(ctx)
    res = respond_to(req)
    res
  ensure
    SpinelHttp::HttpLogSwitch.installed_switch.swap_context(saved)
  end

  def respond_to(req)
    res = SpinelHttp::Response.new
    case req.path
    when "/stream"
      res.body_writer = LoggingWriter.new(false)
    when "/stream_boom"
      res.body_writer = LoggingWriter.new(true)
    when "/stream_gone"
      res.body_writer = GoneWriter.new(req.query_string)
    when "/upgrade"
      res.set_header("Upgrade", "websocket")
      res.upgrade!(LoggingWriter.new(false))
    when "/upgrade_boom"
      res.set_header("Upgrade", "websocket")
      res.upgrade!(BrokenUpgrade.new)
    when "/id/boom"
      raise "kaboom with an id"
    when "/id/reject"
      raise SpinelHttp::QueryTooDeep, "nested too deeply (limit 32)"
    when "/boom"
      raise "kaboom without an id"
    else
      res.content_type = "text/plain"
      res.body = "plain #{req.request_id}"
    end
    res
  end
end

# The context current on the connection thread once a writer had run, one
# entry per writer.
$after_writer = Array.new(0) { "" }

class ContextAfterWriterServer < SpinelHttp::Server
  private

  def run_writer_scoped(writer, sink, ctx)
    ok = super
    $after_writer << SpinelHttp::HttpLogSwitch.installed_switch.current_context.context_tag
    ok
  end
end

# A stream server, its client's whole answer to one raw request, and the
# server stopped.
def stream_exchange(raw)
  server = SpinelHttp::Server.new(StreamApp.new, port: 0, read_timeout: 1, logger: $stream_logger)
  server.start
  c = RawClient.new(server.port)
  c.send_raw(raw)
  out = c.read_to_close
  c.close
  server.stop
  out
end

$log = StringIO.new
$server = SpinelHttp::Server.new(ServerTestApp.new, port: 0, read_timeout: 1,
                                 max_head_bytes: 1024, max_body_bytes: 64, logger: TestLog.new($log))
$server.start

test "port 0 binds an ephemeral port" do
  assert $server.port > 0
  assert_equal "127.0.0.1", $server.host
end

test "two keep-alive requests on one socket get two responses" do
  c = RawClient.new($server.port)
  first = c.get("/hello")
  second = c.get("/missing")
  assert_equal "HTTP/1.1 200 OK", first.status_line
  assert_equal "hi", first.body
  assert_equal "keep-alive", first.header("connection")
  assert_equal "HTTP/1.1 404 Not Found", second.status_line
  assert_equal "Not Found", second.body
  assert c.silent_for?(0.2)
  c.close
end

test "pipelined requests are answered in order" do
  c = RawClient.new($server.port)
  c.send_raw("GET /hello HTTP/1.1\r\nHost: t\r\n\r\nGET /nope HTTP/1.1\r\nHost: t\r\n\r\n")
  assert_equal "HTTP/1.1 200 OK", c.read_response(false).status_line
  assert_equal "HTTP/1.1 404 Not Found", c.read_response(false).status_line
  c.close
end

test "Connection: close closes the socket after one response" do
  c = RawClient.new($server.port)
  res = c.get("/hello", "Connection: close\r\n")
  assert_equal "hi", res.body
  assert_equal "close", res.header("connection")
  assert c.closed_by_server?
  c.close
end

test "HTTP/1.0 without keep-alive closes after one response" do
  c = RawClient.new($server.port)
  c.send_raw("GET /hello HTTP/1.0\r\n\r\n")
  assert_equal "hi", c.read_response(false).body
  assert c.closed_by_server?
  c.close
end

test "HEAD returns headers with Content-Length and no body" do
  c = RawClient.new($server.port)
  c.send_raw("HEAD /hello HTTP/1.1\r\nHost: t\r\n\r\n")
  res = c.read_response(true)
  assert_equal "HTTP/1.1 200 OK", res.status_line
  assert_equal "2", res.header("content-length")
  assert_equal "", res.body
  # the next response starts right away: no stray body bytes in between
  assert_equal "hi", c.get("/hello").body
  c.close
end

test "every response the server writes carries the security defaults" do
  c = RawClient.new($server.port)
  ok = c.get("/hello")
  assert_equal "nosniff", ok.header("x-content-type-options")
  assert_equal "SAMEORIGIN", ok.header("x-frame-options")
  c.send_raw("HEAD /hello HTTP/1.1\r\nHost: t\r\n\r\n")
  head = c.read_response(true)
  assert_equal "nosniff", head.header("x-content-type-options")
  assert_equal "SAMEORIGIN", head.header("x-frame-options")
  missing = c.get("/nope")
  assert_equal "HTTP/1.1 404 Not Found", missing.status_line
  assert_equal "nosniff", missing.header("x-content-type-options")
  assert_equal "SAMEORIGIN", missing.header("x-frame-options")
  c.close
  # the Server's own answers: 400, 411, 413 (written by reject) and the 500
  # for an exception in the app
  [["NONSENSE\r\n\r\n", "400"],
   ["POST /echo HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: chunked\r\n\r\n", "411"],
   ["POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 65\r\n\r\n", "413"]].each do |raw, status|
    r = RawClient.new($server.port)
    r.send_raw(raw)
    res = r.read_response(false)
    assert_includes res.status_line, status
    assert_equal "nosniff", res.header("x-content-type-options")
    assert_equal "SAMEORIGIN", res.header("x-frame-options")
    r.close
  end
  b = RawClient.new($server.port)
  boom = b.get("/boom", "Connection: close\r\n")
  assert_equal "HTTP/1.1 500 Internal Server Error", boom.status_line
  assert_equal "nosniff", boom.header("x-content-type-options")
  assert_equal "SAMEORIGIN", boom.header("x-frame-options")
  b.close
end

test "POST with a Content-Length body is echoed back" do
  c = RawClient.new($server.port)
  c.send_raw("POST /echo HTTP/1.1\r\nHost: t\r\nContent-Type: application/json\r\nContent-Length: 13\r\n\r\n")
  c.send_raw("{\"a\":\"hello\"}")
  res = c.read_response(false)
  assert_equal "HTTP/1.1 200 OK", res.status_line
  assert_equal "application/json", res.header("content-type")
  assert_equal "{\"a\":\"hello\"}", res.body
  c.close
end

test "malformed request line gets 400 and the connection closes" do
  c = RawClient.new($server.port)
  c.send_raw("NONSENSE\r\n\r\n")
  res = c.read_response(false)
  assert_equal "HTTP/1.1 400 Bad Request", res.status_line
  assert_equal "close", res.header("connection")
  assert c.closed_by_server?
  c.close
end

test "an oversized head gets 400 and the connection closes" do
  c = RawClient.new($server.port)
  c.send_raw("GET /hello HTTP/1.1\r\nX-Big: #{"a" * 2000}\r\n\r\n")
  assert_equal "HTTP/1.1 400 Bad Request", c.read_response(false).status_line
  assert c.closed_by_server?
  c.close
end

test "a body over max_body_bytes gets 413 and the connection closes" do
  c = RawClient.new($server.port)
  c.send_raw("POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 65\r\n\r\n")
  assert_equal "HTTP/1.1 413 Content Too Large", c.read_response(false).status_line
  assert c.closed_by_server?
  c.close
end

# The status line of the answer to one request head announcing `length`
# bytes, none of which is sent: a 413 comes before the body is read.
def announced(port, target, length)
  c = RawClient.new(port)
  c.send_raw("POST #{target} HTTP/1.1\r\nHost: t\r\nContent-Length: #{length}\r\n\r\n")
  line = c.read_response(false).status_line
  c.close
  line
end

test "body_limits lowers or raises max_body_bytes under a path, before the body is read" do
  server = SpinelHttp::Server.new(ServerTestApp.new, port: 0, read_timeout: 1, max_body_bytes: 64,
                                  body_limits: { "/hooks/" => 8, "/echo" => 100 }, logger: TestLog.new($log))
  server.start
  too_large = "HTTP/1.1 413 Content Too Large"
  assert_equal too_large, announced(server.port, "/hooks/stripe", 9)
  assert_equal too_large, announced(server.port, "/%68ooks//stripe.json?x=1", 9)
  assert_equal too_large, announced(server.port, "/hello", 65)
  assert_equal too_large, announced(server.port, "/echo", 101)
  # past 18 digits: 413 under a raised limit too
  assert_equal too_large, announced(server.port, "/echo", "99999999999999999999999999")
  c = RawClient.new(server.port)
  c.send_raw("POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 100\r\n\r\n#{"a" * 100}")
  assert_equal 100, c.read_response(false).body.bytesize
  # the same connection, another path: each request has its own limit
  c.send_raw("POST /hooks/x HTTP/1.1\r\nHost: t\r\nContent-Length: 8\r\n\r\n12345678")
  assert_equal "HTTP/1.1 404 Not Found", c.read_response(false).status_line
  c.send_raw("POST /hooks/x HTTP/1.1\r\nHost: t\r\nContent-Length: 9\r\n\r\n")
  assert_equal too_large, c.read_response(false).status_line
  assert c.closed_by_server?
  c.close
  server.stop
end

test "a Content-Length too large for an Integer gets 413" do
  c = RawClient.new($server.port)
  c.send_raw("POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 99999999999999999999999999\r\n\r\n")
  assert_equal "HTTP/1.1 413 Content Too Large", c.read_response(false).status_line
  assert c.closed_by_server?
  c.close
end

test "a zero-padded Content-Length is read as its value" do
  c = RawClient.new($server.port)
  c.send_raw("POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 00000000000000000000000002\r\n\r\nok")
  assert_equal "ok", c.read_response(false).body
  c.close
end

test "a head over max_head_bytes with no blank line yet gets 400" do
  c = RawClient.new($server.port)
  c.send_raw("GET /hello HTTP/1.1\r\nX-Big: #{"a" * 2000}")
  assert_equal "HTTP/1.1 400 Bad Request", c.read_response(false).status_line
  assert c.closed_by_server?
  c.close
end

test "a pipelined multibyte body is framed by bytes, not characters" do
  c = RawClient.new($server.port)
  c.send_raw("POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 6\r\n\r\nh\u00e9llo" \
             "POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 2\r\n\r\nab")
  first = c.read_response(false)
  second = c.read_response(false)
  assert_equal "HTTP/1.1 200 OK", first.status_line
  # bytes, not String#==: CRuby reads the socket as ASCII-8BIT
  assert_equal "h\u00e9llo".bytes, first.body.bytes
  assert_equal "HTTP/1.1 200 OK", second.status_line
  assert_equal "ab", second.body
  c.close
end

test "a body with NUL bytes is framed by bytes, not cut at the NUL" do
  c = RawClient.new($server.port)
  # One write, so the server's first readpartial already holds body bytes
  # past a NUL (what every gzip upload carries), plus a pipelined request:
  # read in the body loop, the bytes were appended correctly even before the
  # fix in serve; read with the head, they were cut.
  c.send_raw("POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 9\r\n\r\nab\x00cd\x00\x00ef" \
             "POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 2\r\n\r\nok")
  first = c.read_response(false)
  assert_equal "HTTP/1.1 200 OK", first.status_line
  assert_equal "9", first.header("content-length")
  assert_equal [97, 98, 0, 99, 100, 0, 0, 101, 102], first.body.bytes
  assert_equal "ok", c.read_response(false).body
  c.close
end

test "chunked transfer encoding gets 411 and the connection closes" do
  c = RawClient.new($server.port)
  c.send_raw("POST /echo HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: chunked\r\n\r\n")
  assert_equal "HTTP/1.1 411 Length Required", c.read_response(false).status_line
  assert c.closed_by_server?
  c.close
end

test "an invalid Content-Length gets 400" do
  c = RawClient.new($server.port)
  c.send_raw("POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 1x\r\n\r\n")
  assert_equal "HTTP/1.1 400 Bad Request", c.read_response(false).status_line
  assert c.closed_by_server?
  c.close
end

test "duplicate Content-Length headers get 400 and close the connection" do
  c = RawClient.new($server.port)
  c.send_raw("POST /echo HTTP/1.1\r\nContent-Length: 1\r\ncontent-length: 1\r\n\r\nx")
  assert_equal "HTTP/1.1 400 Bad Request", c.read_response(false).status_line
  assert c.closed_by_server?
  c.close
end

test "a bare LF hiding Transfer-Encoding in a header value gets 400, not a body framed by Content-Length" do
  c = RawClient.new($server.port)
  c.send_raw("POST /echo HTTP/1.1\r\nHost: t\r\nX: a\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n" \
             "0\r\n\r\nGET /hello HTTP/1.1\r\nHost: t\r\n\r\n")
  res = c.read_response(false)
  assert_equal "HTTP/1.1 400 Bad Request", res.status_line
  assert_equal "close", res.header("connection")
  assert c.closed_by_server?
  c.close
end

test "a NUL in a header value gets 400 and the connection closes" do
  c = RawClient.new($server.port)
  c.send_raw("GET /hello HTTP/1.1\r\nHost: t\r\nX: a" + 0.chr + "b\r\n\r\n")
  assert_equal "HTTP/1.1 400 Bad Request", c.read_response(false).status_line
  assert c.closed_by_server?
  c.close
end

test "a header name with a byte outside the token set gets 400" do
  ["Content-Length\v: 2", "X(y): 1", "X\x7F: 1"].each do |line|
    c = RawClient.new($server.port)
    c.send_raw("POST /echo HTTP/1.1\r\nHost: t\r\n#{line}\r\n\r\nok")
    assert_equal "HTTP/1.1 400 Bad Request", c.read_response(false).status_line
    assert c.closed_by_server?
    c.close
  end
end

# ---- protocol boundaries the server takes a position on ----

test "Transfer-Encoding beside a Content-Length is refused, and the bytes behind it are never read as a request" do
  c = RawClient.new($server.port)
  c.send_raw("POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 3\r\nTransfer-Encoding: chunked\r\n\r\n" \
             "0\r\n\r\nGET /hello HTTP/1.1\r\nHost: t\r\n\r\n")
  assert_equal "HTTP/1.1 411 Length Required", c.read_response(false).status_line
  assert c.closed_by_server?
  c.close
end

test "Transfer-Encoding: identity is a transfer coding too: 411" do
  c = RawClient.new($server.port)
  c.send_raw("POST /echo HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: identity\r\nContent-Length: 2\r\n\r\nok")
  assert_equal "HTTP/1.1 411 Length Required", c.read_response(false).status_line
  assert c.closed_by_server?
  c.close
end

test "a rejected request ends the connection: a request pipelined behind it is not answered" do
  c = RawClient.new($server.port)
  c.send_raw("POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 1x\r\n\r\nGET /hello HTTP/1.1\r\nHost: t\r\n\r\n")
  assert_equal "HTTP/1.1 400 Bad Request", c.read_response(false).status_line
  assert c.closed_by_server?
  c.close
end

test "Expect: 100-continue gets no interim response; the body is awaited and answered" do
  c = RawClient.new($server.port)
  c.send_raw("POST /echo HTTP/1.1\r\nHost: t\r\nContent-Type: text/plain\r\nExpect: 100-continue\r\nContent-Length: 2\r\n\r\n")
  assert c.silent_for?(0.3)
  c.send_raw("ok")
  res = c.read_response(false)
  assert_equal "HTTP/1.1 200 OK", res.status_line
  assert_equal "ok", res.body
  c.close
end

test "a head ended by bare LFs is not a head: nothing is answered and the connection closes at read_timeout" do
  c = RawClient.new($server.port)
  c.send_raw("GET /hello HTTP/1.1\nHost: t\n\n")
  assert c.closed_by_server?
  c.close
end

test "an absolute-form target is not rewritten: the handler sees it as the path" do
  c = RawClient.new($server.port)
  res = c.get("http://test/hello")
  assert_equal "HTTP/1.1 404 Not Found", res.status_line
  assert_equal "hi", c.get("/hello").body
  c.close
end

test "HTTP/1.0 with Connection: keep-alive keeps the connection" do
  c = RawClient.new($server.port)
  c.send_raw("GET /hello HTTP/1.0\r\nConnection: keep-alive\r\n\r\n")
  res = c.read_response(false)
  assert_equal "keep-alive", res.header("connection")
  c.send_raw("GET /hello HTTP/1.0\r\n\r\n")
  res = c.read_response(false)
  assert_equal "close", res.header("connection")
  assert c.closed_by_server?
  c.close
end

test "an exception in the app gets 500 and the connection stays usable" do
  c = RawClient.new($server.port)
  res = c.get("/boom")
  assert_equal "HTTP/1.1 500 Internal Server Error", res.status_line
  assert_equal "Internal Server Error", res.body
  assert_logged $log.string, "ERROR", "RuntimeError: kaboom"
  assert_equal "hi", c.get("/hello").body
  c.close
end

test "parameters past Query's limits get 400, not 500, and the connection stays usable" do
  c = RawClient.new($server.port)
  res = c.get("/reject")
  assert_equal "HTTP/1.1 400 Bad Request", res.status_line
  assert_equal "Bad Request", res.body
  assert_includes $log.string, "rejected request (400 Bad Request): nested too deeply (limit 32)"
  refute $log.string.include?("QueryTooDeep: nested"), "a rejected request is not an error-level log line"
  assert_equal "hi", c.get("/hello", "Connection: close\r\n").body
  c.close
end

test "a JSON::NestingError in the app gets 500, the connection is closed and the server keeps serving" do
  c = RawClient.new($server.port)
  res = c.get("/deep")
  assert_equal "HTTP/1.1 500 Internal Server Error", res.status_line
  assert_includes $log.string, "NestingError: nesting of 100 is too deep"
  c.close
  c2 = RawClient.new($server.port)
  assert_equal "hi", c2.get("/hello", "Connection: close\r\n").body
  c2.close
end

test "a JSON::ParserError in the app gets 500 and the server keeps serving" do
  c = RawClient.new($server.port)
  res = c.get("/json")
  assert_equal "HTTP/1.1 500 Internal Server Error", res.status_line
  # Matches either spelling: Spinel 2026.09.12 logged the bare "ParserError";
  # later Spinel and CRuby log "JSON::ParserError".
  assert_includes $log.string, "ParserError: unexpected token"
  c.close
  c2 = RawClient.new($server.port)
  assert_equal "hi", c2.get("/hello", "Connection: close\r\n").body
  c2.close
end

test "a header or cookie stored past set_header's CR/LF check gets 500, and nothing is injected" do
  c = RawClient.new($server.port)
  res = c.get("/inject")
  assert_equal "HTTP/1.1 500 Internal Server Error", res.status_line
  assert_equal "", res.header("injected")
  assert_equal "", res.header("x-bad")
  assert_equal "Internal Server Error", res.body
  assert_logged $log.string, "ERROR", "response not written: header X-Bad must not contain CR or LF"
  # the connection stays as the response would have left it
  cookie = c.get("/inject_cookie")
  assert_equal "HTTP/1.1 500 Internal Server Error", cookie.status_line
  assert_equal "", cookie.header("injected")
  assert_equal "", cookie.header("set-cookie")
  assert_equal "hi", c.get("/hello", "Connection: close\r\n").body
  c.close
end

test "a header name with LF is quoted in the log line, which forges no other" do
  c = RawClient.new($server.port)
  res = c.get("/inject_name", "Connection: close\r\n")
  assert_equal "HTTP/1.1 500 Internal Server Error", res.status_line
  assert_equal "", res.header("forged")
  assert_includes $log.string, "response not written: header \"X-Bad\\nForged: log line\" must not contain CR or LF"
  refute $log.string.include?("\nForged: log line"), "a log line starts with the forged text:\n#{$log.string}"
  c.close
end

test "a streamed body is sent chunked under the request's context, and the terminator ends it" do
  $stream_log = StringIO.new
  $stream_logger = ContextLog.new($stream_log)
  raw = stream_exchange("GET /stream HTTP/1.1\r\nHost: t\r\n\r\n")
  head, body = raw.split("\r\n\r\n", 2)
  assert head.start_with?("HTTP/1.1 200 OK\r\n"), raw
  res = RawResponse.new("", head, "")
  assert_equal "chunked", res.header("transfer-encoding")
  assert_equal "", res.header("content-length")
  assert_equal "close", res.header("connection")
  # two chunks (the empty write sends nothing), then the terminator
  assert_equal "6\r\nstream\r\n2\r\ned\r\n0\r\n\r\n", body
  assert_includes $stream_log.string, "INFO [req-/stream] streaming\n"
end

test "HTTP/1.0 gets a streamed body unframed, and HEAD gets the head only" do
  raw = stream_exchange("GET /stream HTTP/1.0\r\n\r\n")
  head, body = raw.split("\r\n\r\n", 2)
  assert_equal "", RawResponse.new("", head, "").header("transfer-encoding")
  assert_equal "streamed", body
  raw = stream_exchange("HEAD /stream HTTP/1.1\r\nHost: t\r\n\r\n")
  head, body = raw.split("\r\n\r\n", 2)
  assert head.start_with?("HTTP/1.1 200 OK\r\n"), raw
  assert_equal "", body
end

test "a streamed body's writer that raises is logged and reported once, under the request's context" do
  $stream_log = StringIO.new
  $stream_logger = ContextLog.new($stream_log)
  $stream_failures = Array.new(0) { "" }
  raw = stream_exchange("GET /stream_boom HTTP/1.1\r\nHost: t\r\n\r\n")
  assert raw.start_with?("HTTP/1.1 200 OK\r\n"), raw
  # no terminator: nothing can be sent once the writer failed
  assert_equal "", raw.split("\r\n\r\n", 2)[1].to_s
  assert_includes $stream_log.string, "INFO [req-/stream_boom] streaming\n"
  assert_includes $stream_log.string, "ERROR [req-/stream_boom] stream error: RuntimeError: stream broke\n"
  assert_equal ["RuntimeError: stream broke [req-/stream_boom]"], $stream_failures
end

test "a streamed body whose client went away is logged and not reported" do
  $stream_log = StringIO.new
  $stream_logger = ContextLog.new($stream_log)
  $stream_failures = Array.new(0) { "" }
  ["0", "1", "2", "3"].each do |which|
    stream_exchange("GET /stream_gone?#{which} HTTP/1.1\r\nHost: t\r\n\r\n")
  end
  ["Errno::EPIPE", "Errno::ECONNRESET", "EOFError", "IOError"].each do |name|
    assert_includes $stream_log.string, "ERROR [req-/stream_gone] stream error: #{name}: "
  end
  assert_equal 0, $stream_failures.size
end

test "an upgrade gets 101, its own headers only and the writer's bytes unframed" do
  $stream_log = StringIO.new
  $stream_logger = ContextLog.new($stream_log)
  $after_writer = Array.new(0) { "" }
  server = ContextAfterWriterServer.new(StreamApp.new, port: 0, read_timeout: 1, logger: $stream_logger)
  server.start
  c = RawClient.new(server.port)
  c.send_raw("GET /upgrade HTTP/1.1\r\nHost: t\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n")
  raw = c.read_to_close
  c.close
  server.stop
  head, body = raw.split("\r\n\r\n", 2)
  assert head.start_with?("HTTP/1.1 101 Switching Protocols\r\n"), raw
  res = RawResponse.new("", head, "")
  assert_equal "websocket", res.header("upgrade")
  assert_equal "Upgrade", res.header("connection")
  assert_equal "", res.header("transfer-encoding")
  assert_equal "", res.header("content-type")
  assert_equal "", res.header("x-content-type-options")
  assert_equal "streamed", body
  assert_includes $stream_log.string, "INFO [req-/upgrade] streaming\n"
  # the thread's own context is back once the writer has run
  assert_equal ["-"], $after_writer
end

test "an upgraded connection's writer that raises is reported once, under the request's context" do
  $stream_log = StringIO.new
  $stream_logger = ContextLog.new($stream_log)
  $stream_failures = Array.new(0) { "" }
  raw = stream_exchange("GET /upgrade_boom HTTP/1.1\r\nHost: t\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n")
  assert raw.start_with?("HTTP/1.1 101 "), raw
  assert_includes $stream_log.string, "ERROR [req-/upgrade_boom] stream error: ArgumentError: upgrade broke\n"
  assert_equal ["ArgumentError: upgrade broke [req-/upgrade_boom]"], $stream_failures
end

test "an error answer echoes the request's id as X-Request-Id, and its line carries the request's context" do
  $stream_log = StringIO.new
  $stream_logger = ContextLog.new($stream_log)
  server = SpinelHttp::Server.new(StreamApp.new, port: 0, read_timeout: 1, logger: $stream_logger)
  server.start
  c = RawClient.new(server.port)
  boom = c.get("/id/boom")
  assert_equal "HTTP/1.1 500 Internal Server Error", boom.status_line
  assert_equal "id-boom", boom.header("x-request-id")
  rejected = c.get("/id/reject")
  assert_equal "HTTP/1.1 400 Bad Request", rejected.status_line
  assert_equal "id-reject", rejected.header("x-request-id")
  # no id given: none sent
  plain = c.get("/boom")
  assert_equal "HTTP/1.1 500 Internal Server Error", plain.status_line
  assert_equal "", plain.header("x-request-id")
  assert_equal "plain ", c.get("/hello", "Connection: close\r\n").body
  c.close
  server.stop
  assert_includes $stream_log.string, "ERROR [req-/id/boom] RuntimeError: kaboom with an id\n"
  assert_includes $stream_log.string, "INFO [req-/id/reject] rejected request (400 Bad Request): nested too deeply (limit 32)\n"
  assert_includes $stream_log.string, "ERROR [req-/boom] RuntimeError: kaboom without an id\n"
  # the thread's own context is back after each
  assert_equal "-", SpinelHttp::HttpLogSwitch.installed_switch.current_context.context_tag
end

test "an idle keep-alive connection is closed after read_timeout" do
  c = RawClient.new($server.port)
  assert_equal "hi", c.get("/hello").body
  assert c.closed_by_server?
  c.close
end

# Slowloris: a client that sends a byte just inside each read_timeout.
# Trickles `bytes` one at a time, `gap` seconds apart (well inside
# read_timeout), and stops early once the server has answered or closed.
def trickle(c, bytes, gap)
  i = 0
  while i < bytes.bytesize
    break unless c.silent_for?(gap)

    begin
      c.send_raw(bytes.byteslice(i, 1))
    rescue IOError, Errno::EPIPE, Errno::ECONNRESET
      break
    end
    i += 1
  end
  nil
end

# Polls open_connections until it reads `count` (at most 2 s).
def wait_open(server, count)
  tries = 0
  while server.open_connections != count && tries < 200
    sleep 0.01
    tries += 1
  end
  server.open_connections
end

test "a head trickled a byte at a time gets 408 at head_timeout, though no read waits read_timeout" do
  server = SpinelHttp::Server.new(ServerTestApp.new, port: 0, read_timeout: 1, head_timeout: 0.5,
                                  logger: TestLog.new($log))
  server.start
  c = RawClient.new(server.port)
  c.send_raw("GET /hello HTTP/1.1\r\n")
  trickle(c, "X-Slow: aaaaaaaaaaaaaaaaaaaa\r\n", 0.2)
  res = c.read_response(false)
  assert_equal "HTTP/1.1 408 Request Timeout", res.status_line
  assert_equal "close", res.header("connection")
  assert c.closed_by_server?
  c.close
  server.stop
end

test "a body trickled a byte at a time gets 408 at body_timeout" do
  server = SpinelHttp::Server.new(ServerTestApp.new, port: 0, read_timeout: 1, body_timeout: 0.5,
                                  logger: TestLog.new($log))
  server.start
  c = RawClient.new(server.port)
  c.send_raw("POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 20\r\n\r\n")
  trickle(c, "aaaaaaaaaaaaaaaaaaaa", 0.2)
  res = c.read_response(false)
  assert_equal "HTTP/1.1 408 Request Timeout", res.status_line
  assert c.closed_by_server?
  c.close
  server.stop
end

test "head_timeout counts from a head's first byte: an idle keep-alive wait is read_timeout's" do
  server = SpinelHttp::Server.new(ServerTestApp.new, port: 0, read_timeout: 2, head_timeout: 0.3,
                                  body_timeout: 0.3, logger: TestLog.new($log))
  server.start
  c = RawClient.new(server.port)
  assert_equal "hi", c.get("/hello").body
  assert c.silent_for?(0.6)
  assert_equal "hi", c.get("/hello").body
  c.send_raw("POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 2\r\n\r\nok")
  assert_equal "ok", c.read_response(false).body
  c.close
  server.stop
end

test "a connection over max_connections gets 503 and is closed; one more is served once a slot frees" do
  log = StringIO.new
  server = SpinelHttp::Server.new(ServerTestApp.new, port: 0, read_timeout: 5, max_connections: 1,
                                  logger: TestLog.new(log))
  server.start
  first = RawClient.new(server.port)
  assert_equal 1, wait_open(server, 1)
  over = RawClient.new(server.port)
  res = over.read_response(false)
  assert_equal "HTTP/1.1 503 Service Unavailable", res.status_line
  assert_equal "close", res.header("connection")
  assert over.closed_by_server?
  over.close
  again = RawClient.new(server.port)
  assert_equal "HTTP/1.1 503 Service Unavailable", again.read_response(false).status_line
  again.close
  assert_equal 1, LogCapture.count(log.string, "WARN", "max_connections (1) reached")
  assert_equal "hi", first.get("/hello", "Connection: close\r\n").body
  first.close
  assert_equal 0, wait_open(server, 0)
  later = RawClient.new(server.port)
  assert_equal "hi", later.get("/hello", "Connection: close\r\n").body
  later.close
  server.stop
end

test "a failed accept is logged and the server keeps accepting" do
  server = FlakyAcceptServer.new(ServerTestApp.new, port: 0, logger: TestLog.new($log))
  server.start
  c = RawClient.new(server.port)
  assert_equal "hi", c.get("/hello", "Connection: close\r\n").body
  c.close
  assert_logged $log.string, "ERROR", "accept failed: Errno::EMFILE"
  assert_equal 0, $accept_failures
  c = RawClient.new(server.port)
  assert_equal "hi", c.get("/hello", "Connection: close\r\n").body
  c.close
  server.stop
end

test "stop makes the port refuse connections" do
  port = $server.port
  $server.stop
  refused = false
  begin
    TCPSocket.new("127.0.0.1", port).close
  rescue Errno::ECONNREFUSED
    refused = true
  end
  assert refused, "expected the connection to be refused after stop"
end

# The HTTP layer's own log context (spinel-http/log.rb): a context of the
# test's, set on the request by a handler, carrying an id.
class IdLogContext < SpinelHttp::HttpLogContext
  attr_reader :context_id

  def initialize(id)
    @context_id = id
  end
end

REQ1_CONTEXT = IdLogContext.new("req-1")

# A sink that records each line with the thread's context when it was
# written ({SpinelHttp::HttpLogSwitch.installed_switch}'s current).
$context_lines = Array.new(0) { "" }
$context_seen = Array.new(0) { SpinelHttp::HttpLogContext::NONE }

class ContextRecordingLog < SpinelHttp::HttpLog
  def info(msg) = record("info", msg)
  def warn(msg) = record("warn", msg)
  def error(msg) = record("error", msg)

  def record(level, msg)
    $context_lines << "#{level}: #{msg}"
    $context_seen << SpinelHttp::HttpLogSwitch.installed_switch.current_context
    nil
  end
end

CONTEXT_LOG = ContextRecordingLog.new

# /raise sets the request's log context and raises; anything else logs one
# line through the same sink and answers.
class ContextRaisingHandler < SpinelHttp::HttpHandler
  def call(request)
    if request.path == "/raise"
      request.log_context = REQ1_CONTEXT
      raise "context boom"
    end
    CONTEXT_LOG.info("served #{request.path}")
    response = SpinelHttp::Response.new
    response.content_type = "text/plain"
    response.body = "ok"
    response
  end
end

# The switch a framework would install: the thread's context in a
# thread-local slot, so what the Server swaps in can be read back. Installed
# around the next case only.
class ThreadSwitch < SpinelHttp::HttpLogSwitch
  KEY = :server_test_log_context

  def current_context
    value = Thread.current[KEY]
    value.nil? ? SpinelHttp::HttpLogContext::NONE : value
  end

  def swap_context(ctx)
    previous = current_context
    Thread.current[KEY] = ctx.equal?(SpinelHttp::HttpLogContext::NONE) ? nil : ctx
    previous
  end
end

BASE_SWITCH = SpinelHttp::HttpLogSwitch.installed_switch
SpinelHttp::HttpLogSwitch.installed_switch = ThreadSwitch.new

test "a handler's exception is logged under the request's log context; the next request on the connection is under NONE" do
  $context_lines = Array.new(0) { "" }
  $context_seen = Array.new(0) { SpinelHttp::HttpLogContext::NONE }
  server = SpinelHttp::Server.new(ContextRaisingHandler.new, port: 0, logger: CONTEXT_LOG)
  server.start
  c = RawClient.new(server.port)
  assert_equal "HTTP/1.1 500 Internal Server Error", c.get("/raise").status_line
  assert_equal "ok", c.get("/after", "Connection: close\r\n").body
  c.close
  server.stop
  assert_equal ["error: RuntimeError: context boom", "info: served /after"], $context_lines
  assert $context_seen[0].equal?(REQ1_CONTEXT)
  assert_equal "req-1", REQ1_CONTEXT.context_id
  assert $context_seen[1].equal?(SpinelHttp::HttpLogContext::NONE)
  assert SpinelHttp::HttpLogSwitch.installed_switch.current_context.equal?(SpinelHttp::HttpLogContext::NONE)
end
SpinelHttp::HttpLogSwitch.installed_switch = BASE_SWITCH

test "run serves until stop is called" do
  server = SpinelHttp::Server.new(ServerTestApp.new, port: 0, logger: TestLog.new($log))
  runner = Thread.new { server.run }
  sleep 0.01 while server.port == 0
  c = RawClient.new(server.port)
  assert_equal "hi", c.get("/hello", "Connection: close\r\n").body
  c.close
  assert runner.alive?
  server.stop
  runner.join
  refute runner.alive?
end

test "request_stop (what the TERM trap calls) makes run return without joining" do
  server = SpinelHttp::Server.new(ServerTestApp.new, port: 0, logger: TestLog.new($log))
  runner = Thread.new { server.run }
  sleep 0.01 while server.port == 0
  port = server.port
  c = RawClient.new(port)
  assert_equal "hi", c.get("/hello", "Connection: close\r\n").body
  c.close
  server.request_stop
  runner.join
  refute runner.alive?
  refused = false
  begin
    TCPSocket.new("127.0.0.1", port).close
  rescue Errno::ECONNREFUSED
    refused = true
  end
  assert refused, "expected the connection to be refused after request_stop"
end

# The client side of a graceful-shutdown test: the port refuses connections.
def port_refused?(port)
  TCPSocket.new("127.0.0.1", port).close
  false
rescue Errno::ECONNREFUSED
  true
end

test "request_stop waits for a request in flight and answers it completely" do
  server = SpinelHttp::Server.new(ServerTestApp.new, port: 0, logger: TestLog.new($log))
  runner = Thread.new { server.run }
  sleep 0.01 while server.port == 0
  port = server.port
  c = RawClient.new(port)
  $slow_started = false
  c.send_raw("GET /slow HTTP/1.1\r\nHost: t\r\n\r\n")
  sleep 0.01 until $slow_started
  server.request_stop
  sleep 0.3
  # the listener is closed, but run is still draining the slow request
  assert port_refused?(port), "expected the connection to be refused while draining"
  assert runner.alive?
  assert_equal 1, server.open_connections
  res = c.read_response(false)
  assert_equal "HTTP/1.1 200 OK", res.status_line
  assert_equal "slow done", res.body
  assert_equal "close", res.header("connection")
  assert c.closed_by_server?
  c.close
  runner.join
  refute runner.alive?
  assert_equal 0, server.open_connections
end

test "an idle keep-alive connection does not hold up shutdown" do
  server = SpinelHttp::Server.new(ServerTestApp.new, port: 0, read_timeout: 5, drain_timeout: 5.0, logger: TestLog.new($log))
  runner = Thread.new { server.run }
  sleep 0.01 while server.port == 0
  c = RawClient.new(server.port)
  assert_equal "keep-alive", c.get("/hello").header("connection")
  started = Time.now
  server.request_stop
  runner.join
  elapsed = Time.now - started
  assert elapsed < 1.0, "run took #{elapsed}s to return with one idle connection"
  assert c.closed_by_server?
  assert_equal 0, server.open_connections
  c.close
end

test "many idle keep-alive connections are closed by the drain, not waited out" do
  server = SpinelHttp::Server.new(ServerTestApp.new, port: 0, read_timeout: 30, drain_timeout: 5.0, logger: TestLog.new($log))
  runner = Thread.new { server.run }
  sleep 0.01 while server.port == 0
  clients = []
  i = 0
  while i < 20
    c = RawClient.new(server.port)
    assert_equal "keep-alive", c.get("/hello").header("connection")
    clients << c
    i += 1
  end
  assert_equal 20, server.open_connections
  started = Time.now
  server.request_stop
  runner.join
  elapsed = Time.now - started
  assert elapsed < 1.0, "run took #{elapsed}s to return with 20 idle connections"
  assert_equal 0, server.open_connections
  i = 0
  while i < clients.size
    assert clients[i].closed_by_server?
    clients[i].close
    i += 1
  end
end

test "drain_timeout bounds the wait for a request that takes too long" do
  log = StringIO.new
  server = SpinelHttp::Server.new(ServerTestApp.new, port: 0, drain_timeout: 0.3, logger: TestLog.new(log))
  runner = Thread.new { server.run }
  sleep 0.01 while server.port == 0
  c = RawClient.new(server.port)
  $slow_started = false
  c.send_raw("GET /slow HTTP/1.1\r\nHost: t\r\n\r\n")
  sleep 0.01 until $slow_started
  started = Time.now
  server.request_stop
  runner.join
  elapsed = Time.now - started
  assert elapsed < 0.9, "run took #{elapsed}s with drain_timeout 0.3"
  assert_logged log.string, "WARN", "shutting down with 1 connection(s) still open"
  # the request still completes on its own thread; wait for it so its
  # response does not outlive the test
  assert_equal "slow done", c.read_response(false).body
  c.close
end

# A stop requested just as a connection is accepted (StopOnAcceptServer).
# Its first request is answered with Connection: close, and a request
# pipelined behind it is not started: the stopping server finishes the
# response in flight only.
test "a connection accepted as the stop is requested gets its first request answered" do
  server = StopOnAcceptServer.new(ServerTestApp.new, port: 0, read_timeout: 5, drain_timeout: 5.0, logger: TestLog.new($log))
  runner = Thread.new { server.run }
  sleep 0.01 while server.port == 0
  c = RawClient.new(server.port)
  c.send_raw("GET /hello HTTP/1.1\r\nHost: t\r\n\r\nGET /hello HTTP/1.1\r\nHost: t\r\n\r\n")
  res = c.read_response(false)
  assert_equal "HTTP/1.1 200 OK", res.status_line
  assert_equal "hi", res.body
  assert_equal "close", res.header("connection")
  assert c.closed_by_server?
  c.close
  runner.join
  assert_equal 0, server.open_connections
end

# The client's request arrives a little after the accept: the connection is
# still waited on (FIRST_REQUEST_GRACE) rather than closed by the drain.
# 0.1 s is after the drain's first pass (it starts as soon as the accept
# has requested the stop) and leaves most of the 0.5 s grace as margin.
test "a connection accepted as the stop is requested is answered when its request comes a moment later" do
  server = StopOnAcceptServer.new(ServerTestApp.new, port: 0, read_timeout: 5, drain_timeout: 5.0, logger: TestLog.new($log))
  runner = Thread.new { server.run }
  sleep 0.01 while server.port == 0
  c = RawClient.new(server.port)
  sleep 0.1
  c.send_raw("GET /hello HTTP/1.1\r\nHost: t\r\n\r\n")
  res = c.read_response(false)
  assert_equal "hi", res.body
  assert_equal "close", res.header("connection")
  c.close
  runner.join
end

# A connection that never sends (a browser's spare, preconnected socket)
# holds the stop up for FIRST_REQUEST_GRACE at most, not drain_timeout;
# one accepted longer ago than that is closed at once, as an idle
# keep-alive connection is. The first measurement starts before the server
# listens, so it holds the start-up and the connect as well as the grace:
# its bound is half of drain_timeout (5 s), far from the 5 s a stop that
# waited for the drain would take, and wide enough for a loaded machine
# (a macOS runner measured 1.0097 s against a bound of 1.0, 2026-11-15).
test "a connection that sends nothing holds up the stop for the first-request grace at most" do
  server = StopOnAcceptServer.new(ServerTestApp.new, port: 0, read_timeout: 30, drain_timeout: 5.0, logger: TestLog.new($log))
  started = Time.now
  runner = Thread.new { server.run }
  sleep 0.01 while server.port == 0
  c = RawClient.new(server.port)
  runner.join
  elapsed = Time.now - started
  assert elapsed < 2.5, "run took #{elapsed}s with a silent fresh connection"
  assert c.closed_by_server?
  c.close

  server = SpinelHttp::Server.new(ServerTestApp.new, port: 0, read_timeout: 30, drain_timeout: 5.0, logger: TestLog.new($log))
  runner = Thread.new { server.run }
  sleep 0.01 while server.port == 0
  c = RawClient.new(server.port)
  sleep 0.01 while server.open_connections == 0
  sleep SpinelHttp::Server::FIRST_REQUEST_GRACE + 0.1
  started = Time.now
  server.request_stop
  runner.join
  elapsed = Time.now - started
  assert elapsed < 0.5, "run took #{elapsed}s with a connection silent since before the stop"
  assert c.closed_by_server?
  c.close
end

# The server's own listener: closing it would reset what is in its queue,
# so the connections the kernel has queued when the loop sees the stop are
# taken in and answered first.
test "connections still in the accept queue at the stop are answered, not reset" do
  $hold_accept = true
  $accept_held = false
  $second_queued = false
  begin
    server = StopOnAcceptServer.new(ServerTestApp.new, port: 0, read_timeout: 5, drain_timeout: 5.0, logger: TestLog.new($log))
    runner = Thread.new { server.run }
    sleep 0.01 while server.port == 0
    port = server.port
    first = RawClient.new(port)
    first.send_raw("GET /hello HTTP/1.1\r\nHost: t\r\n\r\n")
    sleep 0.01 until $accept_held
    second = RawClient.new(port)
    second.send_raw("GET /hello HTTP/1.1\r\nHost: t\r\n\r\n")
    $second_queued = true
    assert_equal "hi", first.read_response(false).body
    res = second.read_response(false)
    assert_equal "hi", res.body
    assert_equal "close", res.header("connection")
    first.close
    second.close
    runner.join
    assert port_refused?(port)
  ensure
    # a failure before the first accept must not leave it set for later tests
    $hold_accept = false
  end
end

# One failed accept in the sweep (AbortInSweepServer) is logged and the
# sweep goes on: the connection queued behind it is answered, not reset
# when the listener closes.
test "a failed accept in the stop's sweep does not end it: what is queued behind is answered" do
  $accept_held = false
  $second_queued = false
  $sweep_aborts = 1
  begin
    log = StringIO.new
    server = AbortInSweepServer.new(ServerTestApp.new, port: 0, read_timeout: 5, drain_timeout: 5.0, logger: TestLog.new(log))
    runner = Thread.new { server.run }
    sleep 0.01 while server.port == 0
    port = server.port
    first = RawClient.new(port)
    first.send_raw("GET /hello HTTP/1.1\r\nHost: t\r\n\r\n")
    sleep 0.01 until $accept_held
    second = RawClient.new(port)
    second.send_raw("GET /hello HTTP/1.1\r\nHost: t\r\n\r\n")
    $second_queued = true
    assert_equal "hi", first.read_response(false).body
    res = second.read_response(false)
    assert_equal "hi", res.body
    assert_equal "close", res.header("connection")
    first.close
    second.close
    runner.join
    assert_equal 0, $sweep_aborts
    assert_logged log.string, "ERROR", "accept failed: Errno::ECONNABORTED"
    assert port_refused?(port)
  ensure
    $sweep_aborts = 0
  end
end

# When a supervising process hands the listener down, it keeps its own
# copy (here `supervisor`, a dup): what is queued at the
# stop stays queued, and the next server on the same socket answers it.
# The two servers answer differently, so the body says which one did.
test "with an inherited listener, connections queued at the stop are left for the next server" do
  $hold_accept = true
  $accept_held = false
  $second_queued = false
  begin
    held = TCPServer.new("127.0.0.1", 0)
    held.autoclose = false
    port = held.addr[1]
    supervisor = held.dup
    supervisor.autoclose = false
    server = StopOnAcceptServer.new(ServerTestApp.new, port: port, listen_fd: held.fileno,
                                    read_timeout: 5, drain_timeout: 5.0, logger: TestLog.new($log))
    # already listening: a client may connect before the server starts
    runner = Thread.new { server.run }
    first = RawClient.new(port)
    first.send_raw("GET /hello HTTP/1.1\r\nHost: t\r\n\r\n")
    sleep 0.01 until $accept_held
    second = RawClient.new(port)
    second.send_raw("GET /next HTTP/1.1\r\nHost: t\r\n\r\n")
    $second_queued = true
    assert_equal "hi", first.read_response(false).body
    first.close
    runner.join
    following = SpinelHttp::Server.new(BareHandler.new, port: port, listen_fd: supervisor.fileno, logger: TestLog.new($log))
    following.start
    assert_equal "bare /next", second.read_response(false).body
    second.close
    following.stop
    assert port_refused?(port)
  ensure
    # a failure before the first accept must not leave it set for later tests
    $hold_accept = false
  end
end

test "PortInUse names the reason the port could not be bound" do
  denied = SpinelHttp::PortInUse.new("127.0.0.1", 80, SpinelHttp::PortInUse::PERMISSION_DENIED)
  assert_equal "port 80 on 127.0.0.1 cannot be bound: permission denied (ports below 1024 need root or a capability)", denied.message
  assert_equal 80, denied.port
  busy = SpinelHttp::PortInUse.new("127.0.0.1", 3000)
  assert_equal "port 3000 on 127.0.0.1 is already in use", busy.message
  assert_equal "is already in use", busy.reason
  assert_equal SpinelHttp::PortInUse::PERMISSION_DENIED, denied.reason
end

# Exercises the real, compiled bind path (not a hand-built PortInUse): under
# Spinel, TCPServer.new on port 80 without root raises Errno::ECONNREFUSED,
# the same exception a busy port raises, so this is the only way to catch a
# regression where bind_listener's privileged_denied? stops reclassifying it
# and the operator sees "already in use" for a port that was never in use.
#
# spin test captures the program's stdout AND stderr (2>&1) and diffs them
# against the snapshot, so a skip line on either stream breaks the run. The
# two skip branches (root, or port 80 already taken) therefore write their
# reason to $log (the test's StringIO) and make two placeholder assertions,
# the number the real path makes, so the "N tests, M assertions" summary is
# byte-identical on every path.
test "starting a server on port 80 as non-root reports permission denied" do
  if Process.uid == 0
    $log.puts "skip: port 80 permission test needs a non-root user (running as root)"
    assert_equal 0, Process.uid
    # what Server#privileged_denied? computes for root: not a permission problem
    assert_equal false, (80 < 1024 && Process.uid != 0)
  else
    listening = true
    begin
      probe = TCPSocket.new("127.0.0.1", 80)
      probe.close
    rescue StandardError
      listening = false
    end
    if listening
      $log.puts "skip: port 80 permission test needs the port free (something is already listening on 80)"
      assert listening, "probe connected to 127.0.0.1:80"
      assert_equal 0, $log.string.index("skip: port 80 permission test needs the port free").to_i
    else
      priv_server = SpinelHttp::Server.new(ServerTestApp.new, host: "127.0.0.1", port: 80, logger: TestLog.new($log))
      message = assert_raises("SpinelHttp::PortInUse") { priv_server.start }
      assert_equal "port 80 on 127.0.0.1 cannot be bound: permission denied (ports below 1024 need root or a capability)", message
    end
  end
end

# Answers with its tag and counts what it answered, so a test can tell which
# of two servers on one port took a connection.
class TaggedHandler < SpinelHttp::HttpHandler
  attr_reader :hits

  def initialize(tag)
    @tag = tag
    @hits = 0
  end

  def call(request)
    @hits += 1
    response = SpinelHttp::Response.new
    response.content_type = "text/plain"
    response.body = @tag
    response
  end
end

def reuse_port_server(handler, host, port)
  SpinelHttp::Server.new(handler, host: host, port: port, reuse_port: true, logger: TestLog.new($log))
end

def reuse_port_get(port, host = "127.0.0.1")
  c = RawClient.new(port, host)
  res = c.get("/", "Connection: close\r\n")
  c.close
  res
end

# The kernel's split is Linux's: macOS binds both and gives every connection
# to one of them, so there the test only asserts that one answered (the same
# number of assertions on either path, for the snapshot).
test "reuse_port lets two servers bind one port and both answer" do
  first = TaggedHandler.new("first")
  second = TaggedHandler.new("second")
  a = reuse_port_server(first, "127.0.0.1", 0)
  a.start
  b = reuse_port_server(second, "127.0.0.1", a.port)
  b.start
  assert_equal a.port, b.port
  assert a.reuse_port
  assert_equal "HTTP/1.1 200 OK", reuse_port_get(a.port).status_line
  i = 0
  while i < 500 && (first.hits == 0 || second.hits == 0)
    reuse_port_get(a.port)
    i += 1
  end
  if RUBY_PLATFORM.include?("linux")
    assert first.hits > 0 && second.hits > 0, "first #{first.hits}, second #{second.hits} after #{i} connections"
  else
    assert first.hits + second.hits > 0
  end
  # one of them stopping leaves the other on the port
  b.stop
  assert_equal "first", reuse_port_get(a.port).body
  a.stop
end

# In a method of its own so the Server is garbage by the time the test runs
# the collector.
def reuse_port_started_and_stopped
  server = reuse_port_server(TaggedHandler.new("a"), "127.0.0.1", 0)
  server.start
  server.stop
  server.port
end

test "reuse_port survives stop: the port binds again and the collector leaves the number alone" do
  port = reuse_port_started_and_stopped
  # The stopped listener's number is free now, so these take it. A second
  # close of that number, now or by the collector, would end this pipe.
  r, w = IO.pipe
  GC.start
  w.write("alive")
  assert_equal "alive", r.readpartial(16)
  w.close
  r.close
  b = reuse_port_server(TaggedHandler.new("b"), "127.0.0.1", port)
  b.start
  res = reuse_port_get(port)
  assert_equal "HTTP/1.1 200 OK", res.status_line
  assert_equal "b", res.body
  b.stop
  # a plain server takes the port once the reuse_port ones are gone
  plain = SpinelHttp::Server.new(ServerTestApp.new, port: port, logger: TestLog.new($log))
  plain.start
  plain.stop
end

test "a plain listener on the port still raises PortInUse for reuse_port" do
  plain = SpinelHttp::Server.new(ServerTestApp.new, port: 0, logger: TestLog.new($log))
  plain.start
  port = plain.port
  blocked = reuse_port_server(TaggedHandler.new("blocked"), "127.0.0.1", port)
  message = assert_raises("SpinelHttp::PortInUse") { blocked.start }
  assert_equal "port #{port} on 127.0.0.1 #{SpinelHttp::PortInUse::IN_USE}", message
  plain.stop
end

test "a reuse_port listener on the port still raises PortInUse for a plain server" do
  held = reuse_port_server(TaggedHandler.new("held"), "127.0.0.1", 0)
  held.start
  port = held.port
  plain = SpinelHttp::Server.new(ServerTestApp.new, port: port, logger: TestLog.new($log))
  message = assert_raises("SpinelHttp::PortInUse") { plain.start }
  assert_equal "port #{port} on 127.0.0.1 #{SpinelHttp::PortInUse::IN_USE}", message
  held.stop
end

def localhost_addresses
  addresses = []
  Socket.getaddrinfo("localhost", 0, nil, Socket::SOCK_STREAM).each do |_family_name, _port, _name, address, _family, _socktype, _protocol|
    text = address.to_s
    addresses << text unless addresses.include?(text)
  end
  addresses
end

# A plain TCPServer takes the first address of such a name and moves to the
# next when that one is busy, so processes on it would not refuse each other.
# localhost has both families on macOS and in the Linux container, not
# everywhere: with only one it binds (the same number of assertions on either
# path, for the snapshot).
test "reuse_port stops on a name with several addresses and binds a name with one" do
  server = reuse_port_server(TaggedHandler.new("named"), "localhost", 0)
  if localhost_addresses.size > 1
    message = assert_raises("SpinelHttp::PortInUse") { server.start }
    assert_equal "port 0 on localhost #{SpinelHttp::PortInUse::REUSE_PORT_NAME}", message
    assert_includes message, "reuse_port"
  else
    server.start
    assert server.reuse_port
    assert server.port > 0
    assert_equal "named", reuse_port_get(server.port, localhost_addresses.first).body
    server.stop
  end
end

# Whether the machine has ::1 at all varies (a container often does not):
# what must not happen is a bind to some other address.
def ipv6_reuse_port_outcome
  server = reuse_port_server(TaggedHandler.new("six"), "::1", 0)
  server.start
  sock = TCPSocket.new("::1", server.port)
  sock.close
  server.stop
  "answered"
rescue SpinelHttp::PortInUse => e
  e.message
end

test "reuse_port on an IPv6 literal binds it or says why not" do
  outcome = ipv6_reuse_port_outcome
  assert outcome == "answered" || outcome.include?("reuse_port"), outcome
end

test "reuse_port on a host that does not resolve stops with a message naming the setting" do
  server = reuse_port_server(TaggedHandler.new("nowhere"), "no-such-host.invalid", 3000)
  message = assert_raises("SpinelHttp::PortInUse") { server.start }
  assert_equal "port 3000 on no-such-host.invalid #{SpinelHttp::PortInUse::REUSE_PORT_HOST}", message
  assert_includes message, "reuse_port"
end

test "reuse_port on an address this machine does not have stops with the same message" do
  server = reuse_port_server(TaggedHandler.new("elsewhere"), "192.0.2.1", 3000)
  message = assert_raises("SpinelHttp::PortInUse") { server.start }
  assert_equal "port 3000 on 192.0.2.1 #{SpinelHttp::PortInUse::REUSE_PORT_HOST}", message
end

test "reuse_port is off unless asked for" do
  server = SpinelHttp::Server.new(ServerTestApp.new, port: 0, logger: TestLog.new($log))
  refute server.reuse_port
end

# What a child process does with the listening descriptor its supervisor
# hands down: listen on it instead of binding. The Server's
# listener owns the number from start on and closes it at stop, so the
# TCPServer that bound it here is never closed (autoclose off), as a
# supervisor's copy lives in another process.
test "listen_fd serves on an inherited listener instead of binding the port" do
  held = TCPServer.new("127.0.0.1", 0)
  held.autoclose = false
  port = held.addr[1]
  server = SpinelHttp::Server.new(ServerTestApp.new, port: port, listen_fd: held.fileno, logger: TestLog.new($log))
  server.start
  assert_equal port, server.port
  c = RawClient.new(port)
  res = c.get("/hello", "Connection: close\r\n")
  c.close
  assert_equal "HTTP/1.1 200 OK", res.status_line
  assert_equal "hi", res.body
  server.stop
  assert port_refused?(port)
end

def inherited_start_message(fd)
  server = SpinelHttp::Server.new(ServerTestApp.new, port: 3000, listen_fd: fd, logger: TestLog.new($log))
  assert_raises("SpinelHttp::PortInUse") { server.start }
end

# A descriptor that is not open, a regular file, or a socket that does not
# listen: start refuses each with PortInUse, which the caller reports,
# rather than raising Errno or accepting forever on
# something that never yields a connection. One test each, so a failure
# names its case. The file and the connected socket keep their own
# descriptors: start leaves them open.
NOT_LISTENING_MESSAGE = "port 3000 on 127.0.0.1 #{SpinelHttp::PortInUse::NOT_LISTENING}"

# Not a number just closed: the runtime opens descriptors of its own (its
# scheduler's wakeup pipe and poller, created when first needed), and any
# of them may take a freed number again, even a listener an earlier test
# kept, and then no error is the right answer. 900 instead: /dev/fd lists
# this process's open descriptors on Linux and macOS alike, every one is
# below 900, and the kernel hands out the lowest free number, so 900 stays
# closed until everything below it is open.
test "listen_fd naming a descriptor that is not open raises PortInUse" do
  assert Dir.children("/dev/fd").all? { |name| name.to_i < 900 }
  assert_equal NOT_LISTENING_MESSAGE, inherited_start_message(900)
end

test "listen_fd naming a read-only regular file raises PortInUse" do
  file = File.open(__FILE__)
  assert_equal NOT_LISTENING_MESSAGE, inherited_start_message(file.fileno)
  assert_equal "#", file.read(1)
  file.close
end

# Read-write: Spinel's for_fd takes it (its fdopen refuses only a
# descriptor whose access mode does not allow both), and its getsockopt
# answers -1 for ENOTSOCK instead of raising, so the check must not read
# "non-zero" as listening. So would a read-write descriptor of the
# runtime's own, such as a poller, that took a number again.
test "listen_fd naming a read-write regular file raises PortInUse" do
  Dir.mkdir("tmp") unless Dir.exist?("tmp")
  path = "tmp/server_listen_fd_test"
  File.write(path, "#")
  file = File.open(path, "r+")
  assert_equal NOT_LISTENING_MESSAGE, inherited_start_message(file.fileno)
  assert_equal "#", file.read(1)
  file.close
  File.delete(path)
end

test "listen_fd naming a connected socket that does not listen raises PortInUse" do
  held = TCPServer.new("127.0.0.1", 0)
  client = TCPSocket.new("127.0.0.1", held.addr[1])
  assert_equal NOT_LISTENING_MESSAGE, inherited_start_message(client.fileno)
  client.write("x")
  client.close
  held.close
end

# macOS's kernel does not answer SO_ACCEPTCONN (xnu's sogetoptlock has no
# case for it: ENOPROTOOPT), so there the option's read fails for a real
# listener too. This server reads it as failed everywhere, as on macOS:
# the listener must still be served and every other descriptor still
# refused.
class NoAcceptConnServer < SpinelHttp::Server
  private

  def accept_conn_option(listener)
    -1
  end
end

def no_accept_conn_start_message(fd)
  server = NoAcceptConnServer.new(ServerTestApp.new, port: 3000, listen_fd: fd, logger: TestLog.new($log))
  assert_raises("SpinelHttp::PortInUse") { server.start }
end

test "where SO_ACCEPTCONN cannot be read (macOS) an inherited listener is still served" do
  held = TCPServer.new("127.0.0.1", 0)
  held.autoclose = false
  port = held.addr[1]
  server = NoAcceptConnServer.new(ServerTestApp.new, port: port, listen_fd: held.fileno, logger: TestLog.new($log))
  server.start
  c = RawClient.new(port)
  assert_equal "hi", c.get("/hello", "Connection: close\r\n").body
  c.close
  server.stop
  assert port_refused?(port)
end

test "where SO_ACCEPTCONN cannot be read (macOS) a file, a closed number and a connected socket are still refused" do
  assert_equal NOT_LISTENING_MESSAGE, no_accept_conn_start_message(900)
  file = File.open(__FILE__)
  assert_equal NOT_LISTENING_MESSAGE, no_accept_conn_start_message(file.fileno)
  file.close
  Dir.mkdir("tmp") unless Dir.exist?("tmp")
  path = "tmp/server_listen_fd_test"
  File.write(path, "#")
  file = File.open(path, "r+")
  assert_equal NOT_LISTENING_MESSAGE, no_accept_conn_start_message(file.fileno)
  file.close
  File.delete(path)
  held = TCPServer.new("127.0.0.1", 0)
  client = TCPSocket.new("127.0.0.1", held.addr[1])
  assert_equal NOT_LISTENING_MESSAGE, no_accept_conn_start_message(client.fileno)
  client.close
  held.close
end

SpinelHttpTest.summary
