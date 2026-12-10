# frozen_string_literal: true

class RedisClient
  module ConnectionMixin
    attr_accessor :retry_attempt
    attr_reader :config

    def initialize(config)
      @pending_reads = 0
      @retry_attempt = nil
      @config = config
      @server_key = nil
    end

    def reconnect(deadline = nil)
      close
      connect(deadline)
    end

    def close
      @pending_reads = 0
      nil
    end

    def revalidate
      if @pending_reads > 0 || @server_key != @config.server_key
        close
        false
      else
        connected?
      end
    end

    def call(command, timeout, deadline = nil)
      check_blocking_deadline!(timeout, deadline) if deadline
      @pending_reads += 1
      write(command, deadline)
      result = read(connection_timeout(timeout), deadline)
      @pending_reads -= 1
      if result.is_a?(Error)
        result._set_command(command)
        result._set_config(config)
        result._set_retry_attempt(@retry_attempt)
        raise result
      else
        result
      end
    rescue DeadlineExceededError
      abandon_pending_reads
      raise
    end

    def call_pipelined(commands, timeouts, deadline = nil, exception: true)
      if deadline
        blocking_timeouts = timeouts&.compact
        if blocking_timeouts.nil? || blocking_timeouts.empty?
          check_deadline!(deadline)
        elsif blocking_timeouts.any? { |timeout| !timeout || timeout == 0 }
          check_blocking_deadline!(0, deadline)
        else
          check_blocking_deadline!(blocking_timeouts.sum, deadline)
        end
      end
      first_error = last_error = nil

      size = commands.size
      results = Array.new(commands.size)
      @pending_reads += size
      write_multi(commands, deadline)

      size.times do |index|
        timeout = timeouts && timeouts[index]
        result = read(connection_timeout(timeout), deadline)
        @pending_reads -= 1

        # A multi/exec command can return an array of results.
        # An error from a multi/exec command is handled in Multi#_coerce!.
        if result.is_a?(Array)
          result.each do |res|
            res._set_config(config) if res.is_a?(Error)
          end
        elsif result.is_a?(Error)
          result._set_command(commands[index])
          result._set_config(config)
          result._set_retry_attempt(@retry_attempt)

          last_error&._set_next_error(result)
          first_error ||= result
          last_error = result
        end

        results[index] = result
      end

      if first_error && exception
        raise first_error
      else
        results
      end
    rescue DeadlineExceededError
      abandon_pending_reads
      raise
    end

    def abandon_pending_reads
      close if @pending_reads > 0
    end

    # A blocking command that may outlast the deadline is refused rather than
    # aborted mid-flight, as the server could still consume data (e.g. BLPOP).
    def check_blocking_deadline!(timeout, deadline)
      remaining = check_deadline!(deadline)
      return remaining if timeout.nil?

      if !timeout || timeout == 0 || timeout > remaining
        error = DeadlineExceededError.with_config(
          "Deadline exceeded: blocking timeout of #{timeout.inspect} doesn't fit in the #{remaining.round(3)}s left",
          config,
        )
        error._set_retry_attempt(@retry_attempt)
        raise error
      end
      remaining
    end

    def check_deadline!(deadline)
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      if remaining <= 0
        error = DeadlineExceededError.with_config("Deadline exceeded", config)
        error._set_retry_attempt(@retry_attempt)
        raise error
      end
      remaining
    end

    def deadline_timeout(timeout, deadline)
      return timeout unless deadline

      remaining = check_deadline!(deadline)
      timeout && timeout < remaining ? timeout : remaining
    end

    def connection_timeout(timeout)
      return timeout unless timeout && timeout > 0

      # Can't use the command timeout argument as the connection timeout
      # otherwise it would be very racy. So we add the regular read_timeout on top
      # to account for the network delay.
      timeout + config.read_timeout
    end

    def protocol_error(message)
      error = ProtocolError.with_config(message, config)
      error._set_retry_attempt(@retry_attempt)
      error
    end

    def connection_error(message)
      error = ConnectionError.with_config(message, config)
      error._set_retry_attempt(@retry_attempt)
      error
    end
  end
end
