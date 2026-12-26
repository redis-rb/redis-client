# frozen_string_literal: true

require "test_helper"
require "delegate"
require "redis_client/ruby_connection/buffered_io"

class RedisClient
  class BufferedIOTest < RedisClientTestCase
    class EarlyWakeupIO < SimpleDelegator
      def to_io
        self
      end

      def wait_readable(_timeout)
        nil
      end
    end

    # Like an SSLSocket which receives a part of a TLS record: it wakes up, has nothing
    # to read yet, and clears the buffer anyway.
    class PartialRecordIO < SimpleDelegator
      attr_writer :events

      def initialize(io)
        super
        @events = []
      end

      def to_io
        self
      end

      def read_nonblock(_size, buffer = nil, **)
        return super unless event = @events.shift

        buffer.clear
        event
      end

      def wait_readable(_timeout)
        @events.any?
      end
      alias_method :wait_writable, :wait_readable
    end

    def test_timeout_after_a_partial_tls_record
      [[:wait_readable, ReadTimeoutError], [:wait_writable, WriteTimeoutError]].each do |event, error|
        reader, writer = Socket.pair(:UNIX, :STREAM)
        partial_io = PartialRecordIO.new(reader)
        io = RubyConnection::BufferedIO.new(partial_io, read_timeout: 1, write_timeout: 1)
        writer.write("first\r\n")
        assert_equal "first", io.gets_chomp

        partial_io.events = [event, event]
        assert_raises(error) { io.gets_chomp }

        writer.write("second\r\n")
        assert_equal "second", io.gets_chomp
      ensure
        reader&.close
        writer&.close
      end
    end

    def test_early_wakeup_before_the_deadline_waits_again
      reader, writer = Socket.pair(:UNIX, :STREAM)
      io = RubyConnection::BufferedIO.new(EarlyWakeupIO.new(reader), read_timeout: 5, write_timeout: 5)
      assert_raises DeadlineExceededError do
        io.getbyte(RedisClient.now + 0.05)
      end
    ensure
      reader&.close
      writer&.close
    end
  end
end
