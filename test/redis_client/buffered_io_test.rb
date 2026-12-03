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
