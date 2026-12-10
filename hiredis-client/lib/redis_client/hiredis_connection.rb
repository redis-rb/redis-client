# frozen_string_literal: true

require "openssl"
require "redis_client/hiredis_connection.so"
require "redis_client/connection_mixin"

class RedisClient
  class HiredisConnection
    include ConnectionMixin

    class << self
      def ssl_context(ssl_params)
        unless ssl_params[:ca_file] || ssl_params[:ca_path] || ssl_params[:verify_mode] == OpenSSL::SSL::VERIFY_NONE
          default_ca_file = OpenSSL::X509::DEFAULT_CERT_FILE
          default_ca_path = OpenSSL::X509::DEFAULT_CERT_DIR

          if File.readable? default_ca_file
            ssl_params[:ca_file] = default_ca_file
          elsif File.directory? default_ca_path
            ssl_params[:ca_path] = default_ca_path
          end
        end

        HiredisConnection::SSLContext.new(
          ca_file: ssl_params[:ca_file],
          ca_path: ssl_params[:ca_path],
          cert: ssl_params[:cert],
          key: ssl_params[:key],
          hostname: ssl_params[:hostname],
          verify_mode: ssl_params[:verify_mode],
        )
      end
    end

    class SSLContext
      def initialize(ca_file: nil, ca_path: nil, cert: nil, key: nil, hostname: nil, verify_mode: nil)
        if (error = init(ca_file, ca_path, cert, key, hostname, verify_mode))
          raise error
        end
      end
    end

    def initialize(config, connect_timeout:, read_timeout:, write_timeout:, deadline: nil)
      super(config)
      self.connect_timeout = connect_timeout
      self.read_timeout = read_timeout
      self.write_timeout = write_timeout
      connect(deadline)
    end

    def close
      _close
      super
    end

    def reconnect(deadline = nil)
      reconnected = begin
        _reconnect(@config.path, @config.ssl_context, deadline)
      rescue SystemCallError => error
        check_deadline!(deadline) if deadline
        host = @config.path || "#{@config.host}:#{@config.port}"
        error_code = error.class.name.split("::").last
        raise CannotConnectError, "Failed to reconnect to #{host} (#{error_code})"
      end

      if reconnected
        true
      else
        # Reusing the hiredis connection didn't work let's create a fresh one
        super(deadline)
      end
    end

    def connect_timeout=(timeout)
      self.connect_timeout_us = timeout ? (timeout * 1_000_000).to_i : nil
      @connect_timeout = timeout
    end

    def read_timeout=(timeout)
      self.read_timeout_us = timeout ? (timeout * 1_000_000).to_i : nil
      @read_timeout = timeout
    end

    def write_timeout=(timeout)
      self.write_timeout_us = timeout ? (timeout * 1_000_000).to_i : nil
      @write_timeout = timeout
    end

    def read(timeout = nil, deadline = nil)
      if timeout.nil?
        _read(deadline)
      else
        previous_timeout = @read_timeout
        self.read_timeout = timeout == 0 ? nil : timeout
        begin
          _read(deadline)
        ensure
          self.read_timeout = previous_timeout
        end
      end
    rescue SystemCallError, IOError => error
      raise connection_error(error.message)
    rescue Error => error
      error._set_config(config)
      error._set_retry_attempt(@retry_attempt)
      raise error
    end

    def write(command, deadline = nil)
      _write(command)
      flush(deadline)
    rescue SystemCallError, IOError => error
      raise connection_error(error.message)
    rescue Error => error
      error._set_config(config)
      error._set_retry_attempt(@retry_attempt)
      raise error
    end

    def write_multi(commands, deadline = nil)
      commands.each do |command|
        _write(command)
      end
      flush(deadline)
    rescue SystemCallError, IOError => error
      raise connection_error(error.message)
    rescue Error => error
      error._set_config(config)
      error._set_retry_attempt(@retry_attempt)
      raise error
    end

    private

    def connect(deadline = nil)
      @server_key = @config.server_key
      _connect(@config.path, @config.host, @config.port, @config.ssl_context, deadline)
    rescue SystemCallError => error
      check_deadline!(deadline) if deadline
      host = @config.path || "#{@config.host}:#{@config.port}"
      error_code = error.class.name.split("::").last
      raise CannotConnectError, "Failed to connect to #{host} (#{error_code})"
    end
  end
end
