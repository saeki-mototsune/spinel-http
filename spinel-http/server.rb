require "socket"
require "json"
require "spinel-http/parser"
require "spinel-http/request"
require "spinel-http/response"
require "spinel-http/handler"
require "spinel-http/body_writer"
require "spinel-http/client_error"
require "spinel-http/stream_failure"
require "spinel-http/log"
require "spinel-http/body_limits"
require "spinel-http/http2"

module SpinelHttp
  # Raised by Server#start when the listener cannot bind: another process
  # holds the port (EADDRINUSE, or under Spinel a busy privileged port's
  # ECONNREFUSED) or the port is privileged and out of reach (CRuby's EACCES,
  # or under Spinel the same ECONNREFUSED reclassified by bind_listener's
  # privileged_denied? since the exception class alone cannot tell the two
  # apart there) -- its own reason so the operator does not hunt for a
  # process that is not there. With reuse_port a host that does not resolve
  # or is not this machine's is a third reason and a name with several
  # addresses a fourth; with listen_fd, a descriptor that is not a
  # listening socket is a fifth. The message is the HTTP layer's own and
  # names no application's settings; {#reason} is the constant that ends
  # it, for a caller that adds a hint of its own.
  # @api public
  class PortInUse < StandardError
    # @return [Integer] the port that could not be bound
    attr_reader :port

    # Which of the five it is: one of IN_USE, PERMISSION_DENIED,
    # REUSE_PORT_HOST, REUSE_PORT_NAME and NOT_LISTENING, compared with
    # `==`. The message ends with it.
    # @return [String]
    attr_reader :reason

    IN_USE = "is already in use"
    PERMISSION_DENIED = "cannot be bound: permission denied (ports below 1024 need root or a capability)"
    REUSE_PORT_HOST = "cannot be bound with reuse_port: the host is not an address of this machine"
    REUSE_PORT_NAME = "cannot be bound with reuse_port: the host names several addresses"
    NOT_LISTENING = "cannot be served: the inherited descriptor is not a listening socket"

    def initialize(host, port, reason = IN_USE)
      super("port #{port} on #{host} #{reason}")
      @port = port
      @reason = reason
    end
  end

  # A pure-Ruby HTTP/1.1 server: one TCPServer, one green thread per
  # connection, keep-alive and pipelining, and an HttpHandler that turns each
  # Request into a Response. A connection that opens with the HTTP/2
  # preface is served as HTTP/2 instead (h2c with prior knowledge, by an
  # {Http2Session} on the same thread) unless http2: false. A framework on top passes its own handler (one
  # that runs its middleware stack, say); the HTTP layer itself knows only
  # HttpHandler.
  #
  #   server = SpinelHttp::Server.new(MyHandler.new, port: 3000)
  #   server.run   # blocks until server.stop, then drains open connections
  #
  # Graceful shutdown: #request_stop (the TERM trap) or
  # #stop closes the listener; requests already being processed get their
  # response (with Connection: close), idle keep-alive connections are
  # closed, and #run returns once every connection is gone or drain_timeout
  # seconds have passed. A connection the server has taken in but not yet
  # read a request from is not idle: its first request is answered too
  # (waited for FIRST_REQUEST_GRACE at most), since closing it unread is a
  # reset for a client that has already sent it. On its own listener the
  # server also takes in what is still in the listener's queue before it
  # closes it (accept_queued); an inherited one's queue is left for the
  # next process on the socket.
  #
  # reuse_port: true binds with SO_REUSEPORT, so several processes can listen
  # on one port and, on Linux, the kernel splits connections between them.
  # Off, a second server on the port raises PortInUse.
  # @api public
  class Server
    # One open connection, as the drain sees it: its socket, and whether its
    # thread is waiting for the next request on it (idle). The flag is
    # written by the connection's own thread without a lock (no lock per
    # request, NOTES.md rule 15); the drain only reads it. A connection it
    # misses is caught on its next pass, and one it reads late is harmless
    # because the drain shuts only the read side.
    class Connection
      attr_reader :sock, :first_request_grace_end
      attr_accessor :id, :idle, :streaming, :awaiting_first_request
      # The head_timeout deadline first_bytes started while it read the
      # first bytes, for the first head (0.0 when none was started).
      attr_accessor :sniff_deadline

      def initialize(sock)
        @id = 0
        @sock = sock
        @idle = false
        # Until its first request has been read: a stop does not close it
        # unread, and the drain leaves it its first request until
        # first_request_grace_end (Server::FIRST_REQUEST_GRACE after the
        # accept).
        @awaiting_first_request = true
        @first_request_grace_end = Process.clock_gettime(Process::CLOCK_MONOTONIC) + Server::FIRST_REQUEST_GRACE
        # Set while a BodyWriter runs on it: the drain shuts its read side
        # so the writer sees the end (Sink#closed?) and returns.
        @streaming = false
        @sniff_deadline = 0.0
      end
    end

    # Raised while reading a request the server refuses to process; serve
    # answers with this status and closes the connection.
    class Rejected < StandardError
      attr_reader :reject_status

      def initialize(status)
        super("rejected with #{status}")
        @reject_status = status
      end
    end

    READ_CHUNK = 16384
    # How often the accept loop and the drain check whether #stop was
    # called. An idle keep-alive connection does not poll: it waits for its
    # next request for up to read_timeout, and the drain ends that wait.
    ACCEPT_POLL = 0.1
    # The pause after a failed accept in the stop's sweep (accept_queued):
    # one that keeps failing (EMFILE until descriptors are freed) is tried
    # about ten times within the sweep's ACCEPT_POLL, not in a tight loop.
    SWEEP_RETRY = 0.01
    # How long after its accept a connection that has sent nothing yet is
    # left open by a stop for its first request. A client sends its request
    # right after the connect, so this is ample; a socket opened ahead of
    # need (a browser's preconnect) holds the stop up no longer than this.
    FIRST_REQUEST_GRACE = 0.5

    # port is the bound port once #start has run (the ephemeral one with port: 0;
    # the configured one with listen_fd).
    attr_reader :host, :port, :reuse_port

    # listen_fd: a listening descriptor this process inherited (from a
    # supervising process, say), listened on instead of binding host and
    # port; -1, the default, binds. The HTTP layer takes the number only:
    # deciding whether to use one is the caller's.
    # drain_timeout bounds how long #run and #stop wait for requests in
    # flight; keep it below the process manager's stop timeout (systemd's
    # TimeoutStopSec).
    # stream_write_timeout: how long one write of a streaming response may
    # wait for a client that does not read (Sink); an application may pass
    # its stream ping interval.
    # logger: the {HttpLog} the server writes its lines to; the base, the
    # default, writes `"<level>: <msg>"` lines to standard error, and a
    # framework passes its own subclass.
    # read_timeout bounds each wait for more bytes; head_timeout and
    # body_timeout bound the whole head (from its first byte) and the whole
    # body (from the end of the head), so a client that sends a byte just
    # before each read_timeout cannot hold its connection forever: past
    # either it gets 408 and the connection closes.
    # max_connections caps the connections open at once (each is a thread);
    # one accepted over it gets 503 and is closed at once.
    # max_body_bytes: a longer request body is answered 413 before it is
    # read. body_limits lowers or raises that for some paths, `{"/webhooks" =>
    # 8_192}`: an entry's limit holds for its path and everything below it,
    # the longest entry wins, and a final "/" changes nothing. The path is
    # compared decoded, by segments, as Request#path_segments gives it. A
    # path with an encoded slash is read with and without the slash as a
    # separator (then every entry above it counts, not only the longest),
    # one with an extension on its last segment (`/webhooks.json`) with and
    # without it, and the lowest limit of the readings applies: such a
    # spelling keeps a low limit and never gains a raised one. An entry that
    # does not start with "/" or is "/" alone, two entries for one path, and a
    # negative limit are an ArgumentError.
    # http2: a connection that opens with the HTTP/2 connection preface is
    # served as HTTP/2 over cleartext (h2c with prior knowledge, RFC 9113
    # section 3.3); false answers it as HTTP/1.1 would (400).
    # max_streams caps the streams one HTTP/2 connection has open at once
    # (SETTINGS_MAX_CONCURRENT_STREAMS).
    # @api public
    def initialize(handler, host: "127.0.0.1", port: 3000, read_timeout: 15, drain_timeout: 10.0,
                   max_head_bytes: 65536, max_body_bytes: 10_485_760, logger: HttpLog.new,
                   reuse_port: false,
                   stream_write_timeout: 15, listen_fd: -1,
                   head_timeout: 30.0, body_timeout: 120.0, max_connections: 1024,
                   http2: true, max_streams: 100, body_limits: BodyLimits.no_entries)
      @handler = handler
      @http2 = http2
      @listen_fd = listen_fd
      @stream_write_timeout = stream_write_timeout
      @host = host
      @port = port
      @reuse_port = reuse_port
      @reuse_socket = nil
      @read_timeout = read_timeout
      # Float copies, for the deadline arithmetic: a wait is the smaller of
      # read_timeout and the time left (readable_before?).
      @read_wait = read_timeout.to_f
      @head_timeout = head_timeout.to_f
      @body_timeout = body_timeout.to_f
      @max_connections = max_connections
      @drain_timeout = drain_timeout
      @max_head_bytes = max_head_bytes
      @body_limits = BodyLimits.new(max_body_bytes, body_limits)
      @logger = logger
      @running = false
      @accept_thread = nil
      # Connections accepted and not yet closed. Counted under @lock: with
      # SPINEL_WORKERS > 1 connection threads run in parallel. @lock is taken
      # when a connection opens and closes, never per request (NOTES.md rule
      # 15).
      @lock = Mutex.new
      @open_count = 0
      @connections = {}   # Connection#id => Connection, for the drain
      @next_connection_id = 0
      # Set once the cap is reached, cleared once a connection closes below
      # it: the warning is logged once per episode, not per shed connection.
      @at_capacity = false
      # The bytes a connection over max_connections is answered with, built
      # once: shedding allocates no response.
      @overloaded = overloaded_text
      @h2_limits = Http2Limits.new(@read_wait, @head_timeout, @body_timeout, max_head_bytes, @body_limits,
                                   stream_write_timeout, max_streams)
    end

    # Binds, listens and spawns the accept thread; returns once listening.
    # Raises PortInUse when the port cannot be bound. With listen_fd the
    # inherited listener is already bound and listening, and port stays the
    # configured one.
    # @api public
    def start
      # One Spinel worker is faster for an I/O-bound server (NOTES.md rule 15).
      # It must be set before the first Thread.new starts the scheduler.
      ENV["SPINEL_WORKERS"] = "1" unless ENV["SPINEL_WORKERS"]
      listener = bind_listener
      if @listen_fd < 0
        listener.setsockopt(Socket::SOL_SOCKET, Socket::SO_REUSEADDR, 1)
        @port = listener.addr[1]
      end
      @running = true
      @accept_thread = spawn_acceptor(listener)
      nil
    end

    # Starts the server and blocks until #stop or #request_stop is called
    # and the open connections have drained.
    # @api public
    def run
      start
      wait
    end

    # Blocks until #stop or #request_stop is called and the open
    # connections have drained; #start must have run (start first, so a
    # bind failure surfaces before anything announces the server).
    # @api public
    def wait
      thread = @accept_thread
      thread.join unless thread.nil?
      drain
      nil
    end

    # Stops accepting: the accept thread notices within ACCEPT_POLL seconds
    # and closes the listener. Returns once the connections still open have
    # finished their current request (at most drain_timeout seconds).
    # @api public
    def stop
      request_stop
      thread = @accept_thread
      thread.join unless thread.nil?
      drain
      nil
    end

    # Connections accepted and not yet closed.
    # @api public
    def open_connections
      count = 0
      @lock.synchronize { count = @open_count }
      count
    end

    # What a signal handler may call: only clears the flag the accept loop
    # polls, so #run stops accepting within ACCEPT_POLL seconds and then
    # drains, which ends the idle connections. Spinel runs a trap block
    # straight from its C signal handler, where #stop's Thread#join, the
    # drain's sleep and the Mutex are not async-signal-safe.
    # @api public
    def request_stop
      @running = false
      nil
    end

    # What an {Http2Session} calls back: whether the server is still
    # running, its logger, the handler's response for a request (or the
    # error response for what it raised), an error response of a status,
    # and a streaming response's writer run under its log context.
    # @api private
    def h2_running?
      @running
    end

    # @api private
    def h2_logger
      @logger
    end

    # @api private
    def h2_handle(request)
      handle(request)
    end

    # @api private
    def h2_error_response(status)
      error_response(status)
    end

    # @api private
    def h2_run_writer(writer, sink, ctx)
      run_writer_scoped(writer, sink, ctx)
    end

    private

    # The bind failures a busy or privileged port produces, turned into one
    # PortInUse whose message names the host, the port and the reason.
    #
    # CRuby raises Errno::EACCES for a privileged port bound without root, so
    # that rescue is kept. Spinel's TCPServer.new instead raises the same
    # Errno::ECONNREFUSED a busy port would (a compiled binary really run on
    # port 80 as a non-root user printed the "already in use" message), so the
    # exception class cannot tell the two apart there. privileged_denied?
    # decides from context instead: a port below 1024 refused to a non-root
    # process is a permission problem, not a competing listener, because the
    # kernel checks the capability before it checks whether the port is free.
    #
    # An inherited listener is not bound here at all: inherited_listener
    # takes it over by number.
    def bind_listener
      return inherited_listener if @listen_fd >= 0

      @reuse_port ? reuse_port_listener : TCPServer.new(@host, @port)
    rescue Errno::EACCES
      raise PortInUse.new(@host, @port, PortInUse::PERMISSION_DENIED)
    rescue Errno::EADDRINUSE, Errno::ECONNREFUSED
      reason = privileged_denied? ? PortInUse::PERMISSION_DENIED : PortInUse::IN_USE
      raise PortInUse.new(@host, @port, reason)
    end

    def privileged_denied?
      @port < 1024 && Process.uid != 0
    end

    # TCPServer.new has no option for SO_REUSEPORT, which must be set before
    # bind, so the socket is built by hand and handed over by number. The
    # TCPServer then owns the descriptor and accept_loop closes it. The Socket
    # holds the same number: under Spinel and CRuby alike closing it as well
    # (or collecting it with autoclose on) would close whatever has reused
    # the number since, such as a connection, so autoclose goes off and the
    # Socket is only kept alive, never closed.
    def reuse_port_listener
      sock = reuse_port_socket
      sock.autoclose = false
      @reuse_socket = sock
      TCPServer.for_fd(sock.fileno)
    end

    # The descriptor a supervisor handed down, already bound and listening.
    # The same single-owner rule as reuse_port_listener: the TCPServer made
    # here owns the number in this process and accept_loop closes it; the
    # supervisor keeps its own copy open in its own process, so the port
    # stays bound for the next child.
    #
    # A number that is not open, not a socket, or a socket that does not
    # listen is PortInUse::NOT_LISTENING, not an Errno nor an accept loop
    # that fails forever. CRuby's for_fd refuses a non-socket (EBADF);
    # Spinel's refuses a closed number (EBADF) and one its fdopen cannot
    # open read-write (IOError, "fdopen failed": a read-only file, a pipe)
    # but takes any other, so accepting? decides the rest. Until the check
    # passes autoclose is off: a refused number is not this server's, and
    # the collector must not close what something else holds.
    def inherited_listener
      listener = TCPServer.for_fd(@listen_fd)
      listener.autoclose = false
      raise PortInUse.new(@host, @port, PortInUse::NOT_LISTENING) unless accepting?(listener)

      listener.autoclose = true
      listener
    rescue SystemCallError, IOError
      raise PortInUse.new(@host, @port, PortInUse::NOT_LISTENING)
    end

    # Whether the socket listens. Where the kernel answers SO_ACCEPTCONN
    # its answer decides: positive only for a listener (1 on Linux), 0 for
    # a socket that does not listen. macOS's kernel does not answer it at
    # all (xnu's sogetoptlock has no case for the option: ENOPROTOOPT), and
    # Spinel's getsockopt answers -1 for a descriptor that is not a socket
    # instead of raising, so a failed read decides nothing and the
    # addresses do: a socket bound to a port (getsockname) with no peer
    # (getpeername) is taken for the listener. Under Spinel neither call
    # raises; a failure reads as port 0, which is what a read-write file
    # gives, so it is refused; a connected socket has a peer and is
    # refused too. The one descriptor the fallback cannot tell from a
    # listener is a socket bound but never listened on, which no supervisor
    # hands down: on a kernel that does not answer SO_ACCEPTCONN such a
    # socket passes this check, and accept_loop then logs a failed accept
    # every ACCEPT_POLL instead of serving.
    def accepting?(listener)
      answer = accept_conn_option(listener)
      return answer > 0 if answer >= 0

      bound_unconnected?(listener)
    end

    # SO_ACCEPTCONN's value, or -1 when it cannot be read (CRuby raises
    # ENOPROTOOPT on macOS, ENOTSOCK for a non-socket).
    def accept_conn_option(listener)
      listener.getsockopt(Socket::SOL_SOCKET, Socket::SO_ACCEPTCONN).int
    rescue SystemCallError, IOError
      -1
    end

    def bound_unconnected?(listener)
      return false unless listener.addr[1].to_i > 0

      peer_port(listener) == 0
    rescue SystemCallError, IOError
      false
    end

    # The peer's port, 0 for a socket with no peer (CRuby raises ENOTCONN;
    # Spinel answers port 0).
    def peer_port(listener)
      listener.peeraddr[1].to_i
    rescue Errno::ENOTCONN
      0
    end

    # A separate method so its rescue stays away from the raw socket calls'
    # own (EADDRINUSE and EACCES go on to bind_listener). A host without this
    # address, or without IPv6 at all, is the setting's fault, not a busy port.
    def reuse_port_socket
      ip = reuse_port_ip
      family = ip.include?(":") ? Socket::AF_INET6 : Socket::AF_INET
      bind_reuse_port(Socket.new(family, Socket::SOCK_STREAM, 0), Socket.sockaddr_in(@port, ip))
    rescue Errno::EADDRNOTAVAIL, Errno::EAFNOSUPPORT
      raise PortInUse.new(@host, @port, PortInUse::REUSE_PORT_HOST)
    end

    def bind_reuse_port(sock, sockaddr)
      sock.setsockopt(Socket::SOL_SOCKET, Socket::SO_REUSEADDR, 1)
      sock.setsockopt(Socket::SOL_SOCKET, Socket::SO_REUSEPORT, 1)
      sock.bind(sockaddr)
      sock.listen(1024)
      sock
    rescue SystemCallError
      sock.close
      raise
    end

    # The one address @host names. A name with several stops the boot: a plain
    # TCPServer takes the first and moves to the next when that one is busy,
    # so whichever this bound, a process without reuse_port would boot on an
    # address left over instead of being refused.
    def reuse_port_ip
      ips = []
      Socket.getaddrinfo(@host, @port, nil, Socket::SOCK_STREAM).each do |_family_name, _port, _name, address, _family, _socktype, _protocol|
        text = address.to_s
        ips << text unless ips.include?(text)
      end
      raise PortInUse.new(@host, @port, PortInUse::REUSE_PORT_HOST) if ips.empty?
      raise PortInUse.new(@host, @port, PortInUse::REUSE_PORT_NAME) if ips.size > 1

      ips[0]
    rescue SocketError
      raise PortInUse.new(@host, @port, PortInUse::REUSE_PORT_HOST)
    end

    # Waits, in ordinary thread context, until every connection has closed
    # or drain_timeout seconds have passed. Whatever is still open then is
    # cut off when the process exits. Each pass shuts the read side of the
    # connections that are waiting for a next request; one busy with a
    # request answers it with Connection: close (respond) and ends.
    def drain
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      shut_idle_connections
      remaining = open_connections
      while remaining > 0
        if Process.clock_gettime(Process::CLOCK_MONOTONIC) - started >= @drain_timeout
          @logger.warn("shutting down with #{remaining} connection(s) still open after #{@drain_timeout}s")
          break
        end
        sleep ACCEPT_POLL
        shut_idle_connections
        remaining = open_connections
      end
      nil
    end

    # Ends the wait of every connection whose thread is waiting for its next
    # request and has nothing to read yet, by shutting the socket's read
    # side (a connection still awaiting its first request only once its
    # FIRST_REQUEST_GRACE is over): the parked wait_readable wakes at once
    # (CRuby and Spinel alike), the read that follows sees EOF, and serve
    # ends quietly and closes the socket itself. Only the read side,
    # because the snapshot can be stale: a connection that left its wait
    # after the snapshot and has already read its next request still
    # writes the whole response (with Connection: close, since the server
    # is stopping) before it ends. A connection whose next request has
    # arrived is left to read it. Every step tolerates the connection's own
    # thread closing the socket first.
    def shut_idle_connections
      idle = []
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @lock.synchronize do
        @connections.each_value do |c|
          idle << c if c.streaming ||
                       (c.idle && (!c.awaiting_first_request || now >= c.first_request_grace_end))
        end
      end
      i = 0
      while i < idle.size
        conn = idle[i]
        sock = conn.sock
        begin
          # A streaming response's read side is shut whatever is waiting:
          # its writer looks at Sink#wait_closed (SSE) or reads frames
          # (WebSocket), sees EOF and ends the stream.
          if !sock.closed? && (conn.streaming || (conn.idle && sock.wait_readable(0).nil?))
            sock.shutdown(Socket::SHUT_RD)
          end
        rescue IOError, SystemCallError
          # closed by its own thread, or the peer is already gone
        end
        i += 1
      end
      nil
    end

    def spawn_acceptor(listener)
      Thread.new { accept_loop(listener) }
    end

    # A timed wait_readable instead of a bare accept, so #stop does not
    # depend on closing a descriptor another thread is blocked on.
    #
    # A failed accept (EMFILE when descriptors run out, ECONNABORTED when a
    # client resets before we accept it) is logged and retried after a short
    # back-off; only #stop or a closed listener ends the loop.
    def accept_loop(listener)
      while @running && !listener.closed?
        begin
          spawn_connection(accept_client(listener)) unless listener.wait_readable(ACCEPT_POLL).nil?
        rescue StandardError => e
          unless listener.closed?
            @logger.error("accept failed: #{e.class.name}: #{e.message}")
            sleep ACCEPT_POLL
          end
        end
      end
      accept_queued(listener) if @listen_fd < 0
    ensure
      listener.close unless listener.closed?
    end

    # Takes in the connections still in the queue of the server's own
    # listener once it stops: the kernel completed their handshake, the
    # clients may have sent their requests, and closing a listening socket
    # resets everything in its queue. Each is served like any other (its
    # first request answered with Connection: close). Bounded by
    # ACCEPT_POLL, so a steady stream of new clients cannot keep the stop
    # going. An inherited listener is not swept: the supervisor holds the
    # socket open, and the next child on it takes in what is queued.
    #
    # One failed accept does not end the sweep, or everything queued
    # behind it would be reset: ECONNABORTED (a queued client that reset
    # first, as BSD and macOS report it) concerns that client alone, and
    # EMFILE may pass as connections close. Each failure is logged and
    # followed by SWEEP_RETRY's pause, within the same bound.
    def accept_queued(listener)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      while !listener.closed? && Process.clock_gettime(Process::CLOCK_MONOTONIC) - started < ACCEPT_POLL &&
            !listener.wait_readable(0).nil?
        accept_queued_client(listener)
      end
      nil
    end

    # One accept of the sweep. Its own method so the rescue covers a single
    # accept (it takes no block, so the rescue is a plain one under Spinel:
    # NOTES.md rule 11).
    def accept_queued_client(listener)
      spawn_connection(accept_client(listener))
      nil
    rescue StandardError => e
      unless listener.closed?
        @logger.error("accept failed: #{e.class.name}: #{e.message}")
        sleep SWEEP_RETRY
      end
      nil
    end

    def accept_client(listener)
      listener.accept
    end

    # The socket must reach the thread through this method's parameter,
    # never as a Thread.new argument (under Spinel it would lose its type:
    # NOTES.md rule 14).
    # Counted here, on the accept thread, so that once #run has joined it
    # the drain sees every connection; serve's ensure uncounts it. At
    # max_connections the connection is shed instead: no thread.
    def spawn_connection(sock)
      conn = Connection.new(sock)
      admitted = false
      warn_full = false
      @lock.synchronize do
        if @open_count < @max_connections
          admitted = true
          @open_count += 1
          @next_connection_id += 1
          conn.id = @next_connection_id
          @connections[conn.id] = conn
        elsif !@at_capacity
          @at_capacity = true
          warn_full = true
        end
      end
      if admitted
        spawn_serve(sock, conn)
      else
        @logger.warn("max_connections (#{@max_connections}) reached: refusing new connections with 503") if warn_full
        shed(sock)
      end
      nil
    end

    # Answers a connection over max_connections with the prebuilt 503 and
    # closes it, on the accept thread: the answer is a few hundred bytes
    # into a fresh socket's empty send buffer, so the write does not wait.
    def shed(sock)
      sock.write(@overloaded)
      nil
    rescue IOError, SystemCallError
      nil
    ensure
      sock.close unless sock.closed?
    end

    def overloaded_text
      response = error_response(503)
      response.set_header("Connection", "close")
      response.to_http
    end

    # A method of its own, so the block captures the two parameters
    # (NOTES.md rule 14).
    def spawn_serve(sock, conn)
      Thread.new { serve(sock, conn) }
    end

    def connection_closed(conn)
      @lock.synchronize do
        @open_count -= 1
        @connections.delete(conn.id)
        @at_capacity = false if @open_count < @max_connections
      end
      nil
    end

    # One connection: read a head, read its body, run the app, write the
    # response, and loop while the client keeps the connection alive.
    # Every readpartial is preceded by wait_readable (NOTES.md rule 14); a nil
    # wait means the client has been silent for read_timeout seconds. Once a
    # head has begun, it must be whole within head_timeout of its first
    # byte, and the body within body_timeout of the head's end
    # (readable_before?): a 408 otherwise.
    # Once the server is stopping, a connection idle between requests closes
    # (head_readable?) and a response ends the loop (respond answers
    # Connection: close); one that has not had its first request yet waits
    # for it, so that request is answered (the drain bounds the wait).
    #
    # `while true` rather than `loop do`: inside a `loop` block Spinel drops
    # the ivars of a raised exception (Rejected#status reads 0) and skips
    # the value expression of `return value`.
    #
    # All framing is in bytes (byteindex/byteslice): Spinel slices a String
    # holding non-ASCII bytes by character, so `buf[i, n]` would take too many
    # bytes after a UTF-8 body and shift the next pipelined request.
    def serve(sock, conn)
      remote_addr = sock.peeraddr[3].to_s
      buf = +""
      if @http2
        # The first bytes decide: the HTTP/2 preface, or a request head.
        first = first_bytes(sock, conn)
        return if first.empty?

        if first.bytesize >= Http2Session::PREFACE.bytesize && first.byteslice(0, Http2Session::PREFACE.bytesize) == Http2Session::PREFACE
          rest = first.byteslice(Http2Session::PREFACE.bytesize, first.bytesize - Http2Session::PREFACE.bytesize)
          Http2Session.new(self, sock, conn, remote_addr, rest, @h2_limits).h2_serve
          return
        end
        buf << first
      end
      while true
        idx = buf.byteindex(HttpParser::HEAD_END)
        # 0.0 until the head's first byte is here (a pipelined head's is);
        # the first head keeps the deadline first_bytes started
        head_deadline = conn.sniff_deadline
        conn.sniff_deadline = 0.0
        while idx.nil?
          raise Rejected.new(400) if buf.bytesize > @max_head_bytes

          if buf.empty?
            return unless head_readable?(sock, conn)
          else
            head_deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @head_timeout if head_deadline == 0.0
            return unless readable_before?(sock, head_deadline)
          end

          buf << sock.readpartial(READ_CHUNK)
          idx = buf.byteindex(HttpParser::HEAD_END)
        end
        raise Rejected.new(400) if idx > @max_head_bytes

        head = HttpParser.parse_head(buf.byteslice(0, idx))
        # Appended, not assigned (NOTES.md rule 8): `rest` is appended to in the
        # body loop below, which makes Spinel compile it as a growable buffer,
        # and a String ASSIGNED to such a buffer is copied with strlen, so the
        # body was cut at its first NUL byte (every gzip upload has one) and
        # the loop waited for bytes that had already arrived. `<<` copies by
        # the byte length.
        rest = +""
        rest << buf.byteslice(idx + 4, buf.bytesize - idx - 4)

        raise Rejected.new(411) if !head.headers["transfer-encoding"].nil?

        length = body_length(head.headers["content-length"])
        raise Rejected.new(400) if length < 0
        raise Rejected.new(413) if length > 0 && length > @body_limits.body_limit_for(head.target)

        if rest.bytesize < length
          body_deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @body_timeout
          while rest.bytesize < length
            return unless readable_before?(sock, body_deadline)

            rest << sock.readpartial(READ_CHUNK)
          end
        end
        body = rest.byteslice(0, length)
        buf = rest.byteslice(length, rest.bytesize - length)

        request = Request.new(head.method, head.target, head.headers, body, remote_addr, head.http_version)
        conn.awaiting_first_request = false
        break unless respond(sock, request, conn)
      end
    rescue Rejected => e
      reject(sock, e.reject_status)
    rescue HttpParser::ParseError
      reject(sock, 400)
    rescue EOFError, IOError, Errno::ECONNRESET, Errno::EPIPE
      # the client went away; nothing to answer
    rescue StandardError => e
      @logger.error("connection error: #{e.class.name}: #{e.message}")
    ensure
      sock.close unless sock.closed?
      connection_closed(conn)
    end

    # The first bytes of a connection: read until they are no longer the
    # start of the HTTP/2 preface or the whole preface is there, "" when the
    # client was silent for read_timeout (a request head's first byte
    # starts head_timeout, as in serve). Returned, not appended through a
    # parameter (NOTES.md rule 8).
    def first_bytes(sock, conn)
      got = +""
      deadline = 0.0
      while got.bytesize < Http2Session::PREFACE.bytesize
        if got.empty?
          return got unless head_readable?(sock, conn)
        else
          return got unless Http2Session::PREFACE.start_with?(got)

          if deadline == 0.0
            deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @head_timeout
            conn.sniff_deadline = deadline
          end
          return "" unless readable_before?(sock, deadline)
        end
        got << sock.readpartial(READ_CHUNK)
      end
      got
    end

    # Waits for the first bytes of a request head, on a connection with
    # nothing buffered; false once the client has been silent for
    # read_timeout seconds. Such a connection is idle between requests: it
    # is marked idle while it waits, in one park for the whole read_timeout,
    # so that the drain can end that wait when the server stops
    # (shut_idle_connections). The rest of a head that has begun is waited
    # for by readable_before?. It used to wait in ACCEPT_POLL slices
    # to notice the stop itself, which cost a timer and a scheduler turn per
    # idle connection ten times a second (spinel-feedback.md, 4).
    #
    # A connection still awaiting its first request waits for it even when
    # the server is stopping: it was taken in (accepted, perhaps after the
    # TERM, within ACCEPT_POLL) and its client may already have sent the
    # request, so closing it unread would reset the client. The drain ends
    # its wait once its FIRST_REQUEST_GRACE is over.
    def head_readable?(sock, conn)
      # marked first, then the flag read: a stop requested before the mark
      # is seen here, and one requested after it finds the mark
      conn.idle = true
      ready = (@running || conn.awaiting_first_request) && !sock.wait_readable(@read_timeout).nil?
      conn.idle = false
      ready
    end

    # Waits for more of a head or body that has begun: true once there is
    # something to read, false once the client has been silent for
    # read_timeout seconds (the connection closes quietly, as before the
    # deadlines). Each wait is the smaller of read_timeout and the time
    # left until `deadline` (a monotonic clock reading); past the deadline
    # the request is refused with 408, however steadily the client trickles
    # bytes. Two clock readings and Float arithmetic: nothing allocated.
    def readable_before?(sock, deadline)
      left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      raise Rejected.new(408) if left <= 0.0
      return !sock.wait_readable(@read_wait).nil? if left >= @read_wait
      raise Rejected.new(408) if sock.wait_readable(left).nil?

      true
    end

    # Runs the app and writes its response; true when the connection stays
    # open, which it does not once the server is stopping, nor after a
    # streaming response.
    def respond(sock, request, conn)
      response = handle(request)
      writer = response.body_writer
      return respond_streaming(sock, request, response, writer, conn) unless writer.nil?

      keep_alive = request.keep_alive? && @running
      connection = keep_alive ? "keep-alive" : "close"
      response.set_header("Connection", connection)
      sock.write(response_text(response, request.head?, connection))
      keep_alive
    end

    # The bytes of `response`, or of a 500 when Response#to_http refuses it:
    # a header or cookie with CR or LF, stored through Response#headers or
    # #cookies directly, past set_header's check. The 500 keeps the
    # connection as the response would have. A plain method for the rescue
    # (NOTES.md rule 11).
    def response_text(response, head_only, connection)
      response.to_http(head_only)
    rescue ArgumentError => e
      @logger.error("response not written: #{e.message}")
      refused = error_response(500)
      refused.set_header("Connection", connection)
      refused.to_http(head_only)
    end

    # A streaming response: the head with
    # `Transfer-Encoding: chunked` (HTTP/1.1) or no framing (HTTP/1.0, and
    # a 101 upgrade), then the writer on this thread, then the terminating
    # chunk; always false, so serve closes the connection. A HEAD request
    # gets the head only. What the writer raises is logged (and reported,
    # unless the client went away: run_writer) and ends the connection
    # without the terminator: nothing can be sent at that point.
    def respond_streaming(sock, request, response, writer, conn)
      upgrade = response.upgrade?
      response.set_header("Connection", upgrade ? "Upgrade" : "close")
      if request.head?
        sock.write(response.to_http_head(false))
        return false
      end
      chunked = !upgrade && request.http_version == "HTTP/1.1"
      sock.write(response.to_http_head(chunked))
      sink = Sink.new(sock, chunked, @stream_write_timeout)
      Server.keep_alive_probes(sock)
      conn.streaming = true
      sink.sink_finish if run_writer_scoped(writer, sink, response.body_log_context)
      false
    end

    # {run_writer} under the request's log context
    # ({Response#body_log_context}), swapped through
    # {HttpLogSwitch.installed_switch}, so the writer's lines and the `stream
    # error:` line carry the request's id; this thread's own context is
    # back afterwards, also when the writer raised something run_writer
    # does not rescue. Save, work, restore in `ensure`, no rescue (NOTES.md
    # rule 16).
    def run_writer_scoped(writer, sink, ctx)
      saved = HttpLogSwitch.installed_switch.swap_context(ctx)
      ok = run_writer(writer, sink)
      ok
    ensure
      HttpLogSwitch.installed_switch.swap_context(saved)
    end

    # TCP keep-alive on a streaming connection, best effort: a peer that
    # vanished without a FIN or RST is then found by the kernel's probes
    # (its timing, not ours), besides a write that times out (Sink).
    # Integer socket options work under Spinel (SO_REUSEADDR above).
    def self.keep_alive_probes(sock)
      sock.setsockopt(Socket::SOL_SOCKET, Socket::SO_KEEPALIVE, 1)
      nil
    rescue IOError, SystemCallError
      nil
    end

    # The writer with its rescue, in a plain method (a rescue in a block is a
    # hazard under Spinel: NOTES.md rule 11). False when it raised.
    # Either arm logs the `stream error:` line; a failure is then told to
    # {SpinelHttp.stream_failure} (a no-op until a reporter is installed),
    # under the request's log context (run_writer_scoped). A client
    # that went away (the closed peer serve rescues) is logged only.
    def run_writer(writer, sink)
      writer.write_body(sink)
      true
    rescue EOFError, IOError, Errno::ECONNRESET, Errno::EPIPE => e
      @logger.error("stream error: #{e.class.name}: #{e.message}")
      sink.sink_close!
      false
    rescue StandardError => e
      @logger.error("stream error: #{e.class.name}: #{e.message}")
      sink.sink_close!
      SpinelHttp.stream_failure.stream_failed(e)
      false
    end

    # The handler's Response, or the error response for what it raised.
    def handle(request)
      @handler.call(request)
    rescue StandardError => e
      # StandardError includes JSON::ParserError and JSON::NestingError
      # under Spinel (test/server.rb's /json and /deep hold that), so a
      # handler's bad JSON.parse is a 500 and not the end of the connection
      # thread. SystemStackError / NoMemoryError are not named: nothing
      # proves Spinel's exception table has them (a stack overflow is a
      # SIGSEGV there anyway); the depth limits in Query are the guard
      # against those. ClientError maps and logs (a client's fault is its
      # 4xx at info); a framework's own error pages ask it too.
      response = error_response(classify_scoped(e, request.log_context))
      # The id the handler gave the request ({Request#request_id}), echoed
      # on this answer too (the response the handler had is replaced). The
      # header's name is written out: the HTTP layer names no request-id
      # scheme.
      id = request.request_id
      response.set_header("X-Request-Id", id) unless id.empty?
      response
    end

    # {ClientError.classify} (which logs the error or rejection line) under
    # the request's log context ({Request#log_context}), swapped through
    # {HttpLogSwitch.installed_switch}: the handler's request-id scheme has
    # already put the thread's own context back when the exception gets
    # here, and the line must carry the request's id all the same. The
    # thread's context is back afterwards. Save, work, restore in
    # `ensure`, no rescue (NOTES.md rule 16).
    def classify_scoped(e, ctx)
      saved = HttpLogSwitch.installed_switch.swap_context(ctx)
      status = ClientError.classify(e, @logger)
      status
    ensure
      HttpLogSwitch.installed_switch.swap_context(saved)
    end

    # Writes an error response; serve closes the socket afterwards.
    def reject(sock, status)
      response = error_response(status)
      response.set_header("Connection", "close")
      begin
        sock.write(response.to_http)
      rescue IOError, Errno::ECONNRESET, Errno::EPIPE
        # the client is already gone
      end
      nil
    end

    def error_response(status)
      response = Response.new
      response.reset_to(status)
      response
    end

    # Content-Length as an Integer: 0 when absent, -1 when it is not a plain
    # decimal number (including duplicated headers joined as "5, 5").
    # More than 18 significant digits is read as BodyLimits::OVERSIZED, over
    # every limit (so 413), without calling to_i: Spinel's String#to_i raises RangeError
    # past 2**63-1 instead of saturating or promoting to Bignum.
    def body_length(value)
      return 0 if value.nil?
      return -1 if value.empty? || !HttpParser.digits?(value)

      first = 0
      first += 1 while first < value.bytesize - 1 && value.getbyte(first) == 48
      digits = value.bytesize - first
      return BodyLimits::OVERSIZED if digits > 18

      value.byteslice(first, digits).to_i
    end
  end
end
