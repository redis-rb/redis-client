# frozen_string_literal: true

require "benchmark"
require "test_helper"

class RedisClient
  module ConnectionTests
    def test_connection_working
      assert_equal "PONG", @redis.call("PING")
    end

    def test_connected?
      client = new_client
      refute_predicate client, :connected?

      client.call("PING")
      assert_predicate @redis, :connected?

      @redis.close
      refute_predicate @redis, :connected?

      @redis.call("PING")
      @redis.instance_variable_get(:@raw_connection).close
      refute_predicate @redis, :connected?
    end

    def test_connect_failure
      client = new_client(host: "example.com")
      error = assert_raises RedisClient::ConnectionError do
        client.call("PING")
      end

      assert_match(%r{ \(rediss?://example.com:.*\)$}, error.message)
    end

    def test_redis_down_after_connect
      @redis.call("PING") # force connect
      Toxiproxy[/redis/].down do
        error = assert_raises RedisClient::ConnectionError do
          @redis.call("PING")
        end

        assert_match(%r{ \(rediss?://127.0.0.1:.*\)$}, error.message)
      end
    end

    def test_redis_down_before_connect
      @redis.close
      Toxiproxy[/redis/].down do
        error = assert_raises RedisClient::ConnectionError do
          @redis.call("PING")
        end

        assert_match(%r{ \(rediss?://127.0.0.1:.*\)$}, error.message)
      end
    end

    def test_tcp_connect_upstream_timeout
      @redis.close
      Toxiproxy[/redis/].upstream(:timeout, timeout: 2_000).apply do
        assert_timeout RedisClient::ConnectionError do
          @redis.call("PING")
        end
      end
    end

    def test_tcp_connect_downstream_timeout
      @redis.close
      Toxiproxy[/redis/].upstream(:timeout, timeout: 2_000).apply do
        assert_timeout RedisClient::ConnectionError do
          @redis.call("PING")
        end
      end
    end

    def test_tcp_upstream_timeout
      @redis.call("PING") # pre-connect
      Toxiproxy[/redis/].upstream(:timeout, timeout: 2_000).apply do
        assert_timeout RedisClient::TimeoutError do
          @redis.call("PING")
        end
      end
    end

    def test_tcp_upstream_latency
      @redis.call("PING") # pre-connect
      Toxiproxy[/redis/].upstream(:latency, latency: 2_000).apply do
        assert_timeout RedisClient::TimeoutError do
          @redis.call("PING")
        end
      end
    end

    def test_tcp_downstream_timeout
      @redis.call("PING") # pre-connect
      Toxiproxy[/redis/].downstream(:timeout, timeout: 2_000).apply do
        assert_timeout RedisClient::TimeoutError do
          @redis.call("PING")
        end
      end
    end

    def test_deadline
      @redis.call("PING") # pre-connect
      @redis.timeout = 5
      @redis.with(deadline: 0.1) do
        Toxiproxy[/redis/].downstream(:latency, latency: 2_000).apply do
          assert_timeout RedisClient::DeadlineExceededError do
            @redis.call("PING")
          end
        end
      end
    end

    def test_nested_deadline_cannot_extend_the_outer_one
      @redis.call("PING") # pre-connect
      @redis.timeout = 5
      start = RedisClient.now
      @redis.with(deadline: 0.1) do
        @redis.with(deadline: 5) do
          assert_raises RedisClient::DeadlineExceededError do
            @redis.call("BLPOP", "nested-deadline-list", "1")
          end
        end
      end
      assert_operator RedisClient.now - start, :<, 0.5
    end

    def test_nested_shorter_deadline_applies_then_restores_the_outer_one
      @redis.call("PING") # pre-connect
      @redis.timeout = 5
      @redis.with(deadline: 5) do
        @redis.with(deadline: 0.1) do
          assert_raises RedisClient::DeadlineExceededError do
            @redis.call("BLPOP", "nested-deadline-list", "1")
          end
        end
        assert_nil @redis.call("BLPOP", "nested-deadline-list", "0.2")
      end
    end

    def test_deadline_error_includes_the_server_url
      @redis.call("PING") # pre-connect
      @redis.timeout = 5
      @redis.with(deadline: 0.1) do
        error = assert_raises RedisClient::DeadlineExceededError do
          @redis.call("BLPOP", "deadline-list", "1")
        end
        assert_includes error.message, @redis.config.server_url
      end
    end

    def test_deadline_with_nil_read_timeout
      @redis.call("PING") # pre-connect
      @redis.read_timeout = nil
      @redis.with(deadline: 0.1) do
        assert_raises RedisClient::DeadlineExceededError do
          @redis.call("BLPOP", "deadline-list", "1")
        end
      end
    end

    def test_expired_deadline_does_not_send_the_command
      @redis.call("DEL", "deadline-counter")
      client_id = @redis.call("CLIENT", "ID")

      @redis.with(deadline: 0) do
        assert_raises RedisClient::DeadlineExceededError do
          @redis.call("INCR", "deadline-counter")
        end
        assert_raises RedisClient::DeadlineExceededError do
          @redis.pipelined { |pipeline| pipeline.call("INCR", "deadline-counter") }
        end
      end

      assert_nil @redis.call("GET", "deadline-counter")
      assert_equal client_id, @redis.call("CLIENT", "ID")
    end

    def test_expired_deadline_while_connecting
      client = new_client(id: "deadline-prelude")
      client.with(deadline: 0) do
        assert_raises RedisClient::DeadlineExceededError do
          client.call("PING")
        end
      end

      assert_equal "deadline-prelude", client.call("CLIENT", "GETNAME")
    ensure
      client&.close
    end

    def test_deadline_aborts_the_server_side_blocking_command
      @redis.call("DEL", "deadline-queue")
      client = new_client(timeout: 5)
      client_id = client.call("CLIENT", "ID")
      client.with(deadline: 0.1) do
        assert_raises DeadlineExceededError do
          client.call("BLPOP", "deadline-queue", 1)
        end
      end

      # The server notices the closed socket asynchronously.
      wait_until = RedisClient.now + 0.5
      sleep 0.01 until @redis.call("CLIENT", "LIST", "ID", client_id).empty? || RedisClient.now > wait_until
      assert_equal "", @redis.call("CLIENT", "LIST", "ID", client_id)

      @redis.call("LPUSH", "deadline-queue", "job")
      assert_equal ["job"], @redis.call("LRANGE", "deadline-queue", 0, -1)
    ensure
      client&.close
    end

    def test_deadline_refuses_blocking_calls_that_cannot_fit
      @redis.call("DEL", "deadline-queue")
      client_id = @redis.call("CLIENT", "ID")
      @redis.with(deadline: 0.5) do
        [1, 0, false].each do |timeout|
          error = assert_raises DeadlineExceededError do
            @redis.blocking_call(timeout, "BLPOP", "deadline-queue", timeout || 0)
          end
          assert_includes error.message, "blocking timeout"
        end

        assert_raises DeadlineExceededError do
          @redis.pipelined do |pipeline|
            pipeline.blocking_call(0.3, "BLPOP", "deadline-queue", 0.3)
            pipeline.blocking_call(0.3, "BLPOP", "deadline-queue", 0.3)
          end
        end

        assert_nil @redis.blocking_call(0.1, "BLPOP", "deadline-queue", 0.1)
      end
      assert_equal client_id, @redis.call("CLIENT", "ID")
    end

    def test_deadline_while_reading_a_pipeline
      @redis.call("PING") # pre-connect
      @redis.timeout = 5
      Toxiproxy[/redis/].downstream(:latency, latency: 2_000).apply do
        @redis.with(deadline: 0.2) do
          assert_timeout RedisClient::DeadlineExceededError do
            @redis.pipelined do |pipeline|
              pipeline.call("SET", "deadline-pipeline", "1")
              pipeline.call("GET", "deadline-pipeline")
            end
          end
        end
      end
      assert_equal "1", @redis.call("GET", "deadline-pipeline")
    end

    def test_deadline_while_reading_a_transaction
      @redis.call("PING") # pre-connect
      @redis.timeout = 5
      Toxiproxy[/redis/].downstream(:latency, latency: 2_000).apply do
        @redis.with(deadline: 0.2) do
          assert_timeout RedisClient::DeadlineExceededError do
            @redis.multi do |transaction|
              transaction.call("SET", "deadline-multi", "1")
            end
          end
        end
      end
      assert_equal "1", @redis.call("GET", "deadline-multi")
    end

    def test_tcp_downstream_latency
      @redis.call("PING") # pre-connect
      Toxiproxy[/redis/].downstream(:latency, latency: 2_000).apply do
        assert_timeout RedisClient::TimeoutError do
          @redis.call("PING")
        end
      end
    end

    def test_zero_read_timeout_does_not_wait
      @redis.call("PING") # pre-connect
      @redis.read_timeout = 0
      assert_raises RedisClient::ReadTimeoutError do
        @redis.call("BLPOP", "zero-timeout-list", "1")
      end
    end

    def test_nil_read_timeout_waits
      @redis.call("PING") # pre-connect
      @redis.read_timeout = nil
      assert_nil @redis.call("BLPOP", "nil-timeout-list", "0.1")
    end

    def test_reconnect_on_next_try
      value = "a" * 75
      @redis.call("SET", "foo", value)
      Toxiproxy[/redis/].downstream(:limit_data, bytes: 120).apply do
        assert_equal value, @redis.call("GET", "foo")
        assert_raises RedisClient::ConnectionError do
          @redis.call("GET", "foo")
        end
      end
      refute_predicate @redis, :connected?
      assert_equal value, @redis.call("GET", "foo")
    end

    def test_reconnect_attempts_disabled
      client = new_client(reconnect_attempts: false)
      simulate_network_errors(client, ["PING"]) do
        assert_raises ConnectionError do
          client.call("PING")
        end
      end
    end

    def test_reconnect_attempts_enabled
      client = new_client(reconnect_attempts: 1)
      simulate_network_errors(client, ["PING"]) do
        assert_equal "PONG", client.call("PING")
      end
    end

    def test_reconnect_attempts_enabled_pipelines
      client = new_client(reconnect_attempts: 1)
      simulate_network_errors(client, ["PING"]) do
        assert_equal(["PONG"], client.pipelined { |p| p.call("PING") })
      end
    end

    def test_reconnect_attempts_enabled_transactions
      client = new_client(reconnect_attempts: 1)
      simulate_network_errors(client, ["PING"]) do
        assert_equal(["PONG"], client.multi { |p| p.call("PING") })
      end
    end

    def test_reconnect_attempts_enabled_watching_transactions
      client = new_client(reconnect_attempts: 1)
      simulate_network_errors(client, ["PING"]) do
        assert_raises ConnectionError do
          client.multi(watch: ["foo"]) { |p| p.call("PING") }
        end
      end
    end

    def test_reconnect_attempts_enabled_inside_watching_transactions
      client = new_client(reconnect_attempts: 1)
      simulate_network_errors(client, ["GET"]) do
        assert_raises ConnectionError do
          client.multi(watch: ["foo"]) do |transaction|
            # Since we called WATCH, the connection becomes stateful, so we can't
            # simply reconnect on failure.
            assert_raises ConnectionError do
              client.call("GET", "foo")
            end
            transaction.call("SET", "foo", "2")
          end
        end
      end
    end

    def test_reconnect_with_non_idempotent_commands
      client = new_client(reconnect_attempts: 1)

      simulate_network_errors(client, ["INCR"]) do
        # The INCR command is retried, causing the counter to be incremented twice
        assert_equal 2, client.call("INCR", "counter")
      end
      assert_equal "2", client.call("GET", "counter")
    end

    def test_reconnect_with_call_once
      client = new_client(reconnect_attempts: 1)

      simulate_network_errors(client, ["INCR"]) do
        assert_raises ConnectionError do
          client.call_once("INCR", "counter")
        end
      end
      assert_equal "1", client.call("GET", "counter")
    end

    def test_reconnect_reuse
      5.times do
        @redis.close
        assert_equal "PONG", @redis.call("PING")
      end
    end

    def test_reconnect_config_change
      assert_equal "PONG", @redis.call("PING")
      @redis.close
      @redis.instance_variable_set(:@config, RedisClient.config(**tcp_config, port: 1))
      assert_raises RedisClient::CannotConnectError do
        @redis.call("PING")
      end
    end

    def test_circuit_breaker
      circuit_breaker = CircuitBreaker.new(error_threshold: 3, success_threshold: 2, error_timeout: 1)
      @redis = new_client(circuit_breaker: circuit_breaker)

      assert_equal "PONG", @redis.call("PING")
      Toxiproxy[/redis/].down do
        circuit_breaker.error_threshold.times do
          assert_raises ConnectionError do
            @redis.call("PING")
          end
        end
      end

      assert_equal "PONG", new_client.call("PING")

      assert_raises CircuitBreaker::OpenCircuitError do
        @redis.call("PING")
      end

      assert_raises CircuitBreaker::OpenCircuitError do
        @redis.config.new_client.call("PING")
      end

      travel(circuit_breaker.error_timeout) do
        assert_equal "PONG", @redis.call("PING")
      end
    end

    def test_circuit_breaker_initial_connection_exception
      circuit_breaker = CircuitBreaker.new(error_threshold: 1, success_threshold: 1, error_timeout: 1)
      @redis = new_client(circuit_breaker: circuit_breaker, reconnect_attempts: 2)

      Toxiproxy[/redis/].down do
        error = assert_raises CannotConnectError do
          @redis.call("PING")
        end
        refute_instance_of CircuitBreaker::OpenCircuitError, error
      end
    end

    def test_killed_connection
      client = new_client(reconnect_attempts: 1, id: "background")

      thread = Thread.new do
        client.blocking_call(false, "BLPOP", "list", 0)
      end
      thread.join(0.1)
      assert_predicate thread, :alive?

      second_client = new_client

      id = second_client.call("CLIENT", "LIST").lines.grep(/name=background/)[0].match(/^id=(\d+)/)[1]
      assert_equal 1, second_client.call("CLIENT", "KILL", "ID", id)
      second_client.call("LPUSH", "list", "hello")
      assert_equal ["list", "hello"], thread.join.value
    end

    def test_oom_errors
      config_client = new_client
      old_max_memory = config_client.call("config", "get", "maxmemory").fetch("maxmemory")
      begin
        config_client.call("config", "set", "maxmemory", "1") # 1 byte
        client = new_client
        assert_raises RedisClient::OutOfMemoryError do
          client.call("SET", "foo", "a" * 1000)
        end

        assert_raises RedisClient::OutOfMemoryError do
          client.call("EVAL", "redis.call('SET', 'foo', '#{'a' * 1000}')", 0)
        end
      ensure
        config_client.call("config", "set", "maxmemory", old_max_memory)
      end
    end

    def test_script_errors
      error = assert_raises RedisClient::NoScriptError do
        @redis.call("EVALSHA", "invalid", 0)
      end
      assert_equal "NOSCRIPT", error.code
    end

    def test_idle_timeout
      client = new_client(idle_timeout: 5)
      id = client.call("CLIENT", "ID")
      assert_equal 1, @redis.call("CLIENT", "KILL", "ID", id)

      travel(client.idle_timeout + 1) do
        assert_equal "PONG", client.call("PING")
      end
    end

    def test_no_idle_timeout
      client = new_client(idle_timeout: 5)
      id = client.call("CLIENT", "ID")
      assert_equal 1, @redis.call("CLIENT", "KILL", "ID", id)

      assert_raises ConnectionError do
        client.call("PING")
      end
    end

    private

    def assert_timeout(error, faster_than = ClientTestHelper::DEFAULT_TIMEOUT + 0.2, &block)
      realtime = Benchmark.realtime do
        assert_raises(error, &block)
      end

      assert realtime < faster_than, "Took longer than #{faster_than}s to timeout (#{realtime})"
    end
  end

  class TCPConnectionTest < RedisClientTestCase
    include ClientTestHelper
    include ConnectionTests

    def test_deadline_caps_the_ssl_handshake
      tcp_server = TCPServer.new("127.0.0.1", 0)
      client = new_client(**ssl_config, host: "127.0.0.1", port: tcp_server.addr[1], connect_timeout: 2)

      start = RedisClient.now
      client.with(deadline: 0.2) do
        assert_raises DeadlineExceededError do
          client.call("PING")
        end
      end
      assert_operator RedisClient.now - start, :<, 1
    ensure
      tcp_server&.close
    end

    def test_deadline_while_writing
      tcp_server = TCPServer.new("127.0.0.1", 0)
      session = nil
      server_thread = Thread.new do
        session = tcp_server.accept
        session.readpartial(4096) # HELLO
        session.write("%0\r\n")
        sleep # never read again, so the client's socket buffer fills up
      end

      client = new_client(host: "127.0.0.1", port: tcp_server.addr[1], write_timeout: 5, reconnect_attempts: 0)
      start = RedisClient.now
      client.with(deadline: 0.3) do
        assert_raises DeadlineExceededError do
          client.call("SET", "large", "x" * 20_000_000)
        end
      end
      assert_operator RedisClient.now - start, :<, 1
    ensure
      client&.close
      server_thread&.kill
      session&.close
      tcp_server&.close
    end

    def test_deadline_skips_retries_that_would_overrun_it
      tcp_server = TCPServer.new("127.0.0.1", 0)
      port = tcp_server.addr[1]
      tcp_server.close
      client = new_client(host: "127.0.0.1", port: port, reconnect_attempts: [1.0])

      start = RedisClient.now
      client.with(deadline: 0.3) do
        assert_raises CannotConnectError do
          client.call("PING")
        end
      end
      assert_operator RedisClient.now - start, :<, 0.5
    end

    def test_connecting_to_a_ssl_server
      client = new_client(**ssl_config, ssl: false)
      error = assert_raises CannotConnectError do
        client.call("PING")
      end

      assert_match(%r{ \(rediss?://.*:.*\)$}, error.message)
    end

    def test_protocol_error
      tcp_server = TCPServer.new("127.0.0.1", 0)
      tcp_server.setsockopt(Socket::SOL_SOCKET, Socket::SO_REUSEADDR, true)
      port = tcp_server.addr[1]

      server_thread = Thread.new do
        session = tcp_server.accept
        session.write("invalid")
        session.close
      end

      error = assert_raises RedisClient::ProtocolError do
        new_client(host: "127.0.0.1", port: port).call("PING")
      end

      assert_match(%r{ \(rediss?://127.0.0.1:#{port}\)$}, error.message)
    ensure
      server_thread&.kill
    end

    def test_boolean_replies
      # The RESP3 protocol allows for boolean replies, but I'm not aware of
      # any commands doing so. So to test for potential future commands returning
      # a boolean, we use a fake server.

      tcp_server = TCPServer.new("127.0.0.1", 0)
      tcp_server.setsockopt(Socket::SOL_SOCKET, Socket::SO_REUSEADDR, true)
      port = tcp_server.addr[1]

      server_thread = Thread.new do
        session = tcp_server.accept
        io = RubyConnection::BufferedIO.new(session, read_timeout: 1, write_timeout: 1)
        while command = RESP3.load(io)
          case command.first
          when "HELLO"
            session.write("_\r\n")
          when "ECHO"
            session.write(command[1])
          else
            session.write("-ERR Unknown command #{command.first}\r\n")
          end
        end
        session.close
      end

      client = new_client(host: "127.0.0.1", port: port)
      assert_equal true, client.call("ECHO", "#t\r\n")
      assert_equal false, client.call("ECHO", "#f\r\n")
      assert_nil client.call("ECHO", "_\r\n")
    ensure
      server_thread&.kill
    end

    def test_reconnect_on_readonly
      tcp_server = TCPServer.new("127.0.0.1", 0)
      tcp_server.setsockopt(Socket::SOL_SOCKET, Socket::SO_REUSEADDR, true)
      port = tcp_server.addr[1]

      server_thread = Thread.new do
        session = tcp_server.accept
        io = RubyConnection::BufferedIO.new(session, read_timeout: 1, write_timeout: 1)
        while command = RESP3.load(io)
          case command.first
          when "HELLO"
            session.write("_\r\n")
          when "PING"
            session.write("+PING\r\n")
          when "SET"
            session.write("-READONLY You can't write against a read only replica.\r\n")
          else
            session.write("-ERR Unknown command #{command.first}\r\n")
          end
        end
        session.close
      end

      client = new_client(host: "127.0.0.1", port: port)
      client.call("PING")
      error = assert_raises RedisClient::ReadOnlyError do
        client.call("SET", "foo", "bar")
      end
      refute_predicate client, :connected?
      assert_match(%r{ \(rediss?://127.0.0.1:#{port}\)$}, error.message)
    ensure
      server_thread&.kill
    end

    def test_reconnect_on_masterdown
      tcp_server = TCPServer.new("127.0.0.1", 0)
      tcp_server.setsockopt(Socket::SOL_SOCKET, Socket::SO_REUSEADDR, true)
      port = tcp_server.addr[1]

      server_thread = Thread.new do
        session = tcp_server.accept
        io = RubyConnection::BufferedIO.new(session, read_timeout: 1, write_timeout: 1)
        while command = RESP3.load(io)
          case command.first
          when "HELLO"
            session.write("_\r\n")
          when "PING"
            session.write("+PING\r\n")
          when "SET"
            session.write("-MASTERDOWN Link with MASTER is down and replica-serve-stale-data is set to 'no'\r\n")
          else
            session.write("-ERR Unknown command #{command.first}\r\n")
          end
        end
        session.close
      end

      client = new_client(host: "127.0.0.1", port: port)
      client.call("PING")
      assert_raises RedisClient::MasterDownError do
        client.call("SET", "foo", "bar")
      end
      refute_predicate client, :connected?
    ensure
      server_thread&.kill
    end

    private

    def new_client(**overrides)
      RedisClient.new(**tcp_config, **overrides)
    end
  end

  class SSLConnectionTest < RedisClientTestCase
    include ClientTestHelper
    include ConnectionTests

    def test_connecting_to_a_raw_tcp_server
      client = new_client(**tcp_config, ssl: true)
      assert_raises CannotConnectError do
        client.call("PING")
      end
    end

    def test_lost_connection_does_not_break_other_connections
      context = OpenSSL::SSL::SSLContext.new
      context.cert = OpenSSL::X509::Certificate.new(File.read(Servers::CERTS_PATH.join("redis.crt")))
      context.key = OpenSSL::PKey.read(File.read(Servers::CERTS_PATH.join("redis.key")))
      tcp_server = TCPServer.new("127.0.0.1", 0)
      ssl_server = OpenSSL::SSL::SSLServer.new(tcp_server, context)

      server_thread = Thread.new do
        session = ssl_server.accept
        session.readpartial(1024)
        session.io.close # close the socket without a TLS close_notify
      end

      other_client = new_client(port: tcp_server.addr[1], protocol: 2)
      assert_raises ConnectionError do
        other_client.call("PING")
      end

      # The reply takes a while, so the first read has to wait for it.
      assert_nil @redis.blocking_call(1, "BLPOP", "list", 0.1)
    ensure
      server_thread&.kill
      tcp_server&.close
    end

    def test_write_timeout_when_server_stops_reading
      context = OpenSSL::SSL::SSLContext.new
      context.cert = OpenSSL::X509::Certificate.new(File.read(Servers::CERTS_PATH.join("redis.crt")))
      context.key = OpenSSL::PKey.read(File.read(Servers::CERTS_PATH.join("redis.key")))
      tcp_server = TCPServer.new("127.0.0.1", 0)
      ssl_server = OpenSSL::SSL::SSLServer.new(tcp_server, context)
      session = nil
      server_thread = Thread.new do
        session = ssl_server.accept
        session.readpartial(4096) # HELLO
        session.write("%0\r\n")
        sleep # never read again, so the client's socket buffer fills up
      end

      client = new_client(host: "127.0.0.1", port: tcp_server.addr[1], write_timeout: 0.5, reconnect_attempts: 0)
      writer = Thread.new { client.call("SET", "large", "x" * 20_000_000) }
      writer.report_on_exception = false

      # Thread#join re-raises the writer's error; nil means it was still writing after 5s.
      assert_raises(WriteTimeoutError) do
        flunk("write never timed out") unless writer.join(5)
      end
    ensure
      writer&.kill
      client&.close
      server_thread&.kill
      session&.to_io&.close
      ssl_server&.close
    end

    private

    def new_client(**overrides)
      RedisClient.new(**ssl_config, **overrides)
    end
  end

  class UnixConnectionTest < RedisClientTestCase
    include ClientTestHelper

    def test_connection_working
      assert_equal "PONG", @redis.call("PING")
    end

    def test_missing_socket
      assert_raises RedisClient::CannotConnectError do
        new_client(path: "/tmp/does-not-exist").call("PING")
      end
    end

    private

    def new_client(**overrides)
      RedisClient.new(**unix_config, **overrides)
    end
  end
end
