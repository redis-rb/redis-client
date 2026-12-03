# frozen_string_literal: true

require "io/wait" unless IO.method_defined?(:wait_readable) && IO.method_defined?(:wait_writable)

class RedisClient
  class RubyConnection
    class BufferedIO
      EOL = "\r\n".b.freeze
      EOL_SIZE = EOL.bytesize

      attr_accessor :read_timeout, :write_timeout

      if String.method_defined?(:byteindex) # Ruby 3.2+
        ENCODING = Encoding::UTF_8

        def initialize(io, read_timeout:, write_timeout:, chunk_size: 4096)
          @io = io
          @buffer = +""
          @offset = 0
          @chunk_size = chunk_size
          @read_timeout = read_timeout
          @write_timeout = write_timeout
          @blocking_reads = false
        end

        def gets_chomp(deadline = nil)
          fill_buffer(false, @chunk_size, deadline) if @offset >= @buffer.bytesize
          until eol_index = @buffer.byteindex(EOL, @offset)
            fill_buffer(false, @chunk_size, deadline)
          end

          line = @buffer.byteslice(@offset, eol_index - @offset)
          @offset = eol_index + EOL_SIZE
          line
        end

        def read_chomp(bytes, deadline = nil)
          ensure_remaining(bytes + EOL_SIZE, deadline)
          str = @buffer.byteslice(@offset, bytes)
          @offset += bytes + EOL_SIZE
          str
        end

        private def ensure_line(deadline)
          fill_buffer(false, @chunk_size, deadline) if @offset >= @buffer.bytesize
          until @buffer.byteindex(EOL, @offset)
            fill_buffer(false, @chunk_size, deadline)
          end
        end
      else
        ENCODING = Encoding::BINARY

        def initialize(io, read_timeout:, write_timeout:, chunk_size: 4096)
          @io = io
          @buffer = "".b
          @offset = 0
          @chunk_size = chunk_size
          @read_timeout = read_timeout
          @write_timeout = write_timeout
          @blocking_reads = false
        end

        def gets_chomp(deadline = nil)
          fill_buffer(false, @chunk_size, deadline) if @offset >= @buffer.bytesize
          until eol_index = @buffer.index(EOL, @offset)
            fill_buffer(false, @chunk_size, deadline)
          end

          line = @buffer.byteslice(@offset, eol_index - @offset)
          @offset = eol_index + EOL_SIZE
          line
        end

        def read_chomp(bytes, deadline = nil)
          ensure_remaining(bytes + EOL_SIZE, deadline)
          str = @buffer.byteslice(@offset, bytes)
          @offset += bytes + EOL_SIZE
          str.force_encoding(Encoding::UTF_8)
        end

        private def ensure_line(deadline)
          fill_buffer(false, @chunk_size, deadline) if @offset >= @buffer.bytesize
          until @buffer.index(EOL, @offset)
            fill_buffer(false, @chunk_size, deadline)
          end
        end
      end

      def close
        @io.to_io.close
      end

      def closed?
        @io.to_io.closed?
      end

      def eof?
        @offset >= @buffer.bytesize && @io.eof?
      end

      def with_timeout(new_timeout)
        new_timeout = false if new_timeout == 0

        previous_read_timeout = @read_timeout
        previous_blocking_reads = @blocking_reads

        if new_timeout
          @read_timeout = new_timeout
        else
          @blocking_reads = true
        end

        begin
          yield
        ensure
          @read_timeout = previous_read_timeout
          @blocking_reads = previous_blocking_reads
        end
      end

      def skip(offset, deadline = nil)
        ensure_remaining(offset, deadline)
        @offset += offset
        nil
      end

      def write(string, deadline = nil)
        total = remaining = string.bytesize
        while true
          case bytes_written = @io.write_nonblock(string, exception: false)
          when Integer
            remaining -= bytes_written
            if remaining > 0
              string = string.byteslice(bytes_written..-1)
            else
              return total
            end
          when :wait_readable
            read_timeout = clamp(@read_timeout, deadline)
            unless @io.to_io.wait_readable(read_timeout)
              check_deadline!(deadline)
              raise ReadTimeoutError, "Waited #{read_timeout} seconds" if read_timeout == @read_timeout
            end
          when :wait_writable
            write_timeout = clamp(@write_timeout, deadline)
            unless @io.to_io.wait_writable(write_timeout)
              check_deadline!(deadline)
              raise WriteTimeoutError, "Waited #{write_timeout} seconds" if write_timeout == @write_timeout
            end
          when nil
            raise Errno::ECONNRESET
          else
            raise "Unexpected `write_nonblock` return: #{bytes.inspect}"
          end
        end
      end

      def getbyte(deadline = nil)
        unless byte = @buffer.getbyte(@offset)
          ensure_remaining(1, deadline)
          byte = @buffer.getbyte(@offset)
        end
        @offset += 1
        byte
      end

      def gets_integer(deadline = nil)
        int = 0
        offset = @offset
        while true
          chr = @buffer.getbyte(offset)

          if chr
            if chr == 13 # "\r".ord
              @offset = offset + 2
              break
            else
              int = (int * 10) + (chr - 48)
            end
            offset += 1
          else
            ensure_line(deadline)
            return gets_integer(deadline)
          end
        end

        int
      end

      def gets_signed_integer(deadline = nil)
        if getbyte(deadline) == 45 # "-".ord
          -gets_integer(deadline)
        else
          @offset -= 1
          gets_integer(deadline)
        end
      end

      private

      def ensure_remaining(bytes, deadline)
        needed = bytes - (@buffer.bytesize - @offset)
        if needed > 0
          fill_buffer(true, needed, deadline)
        end
      end

      def fill_buffer(strict, size, deadline)
        remaining = size
        buffer_size = @buffer.bytesize
        start = @offset - buffer_size
        empty_buffer = start >= 0
        read_buffer = nil

        while true
          bytes = if empty_buffer
            @io.read_nonblock([remaining, @chunk_size].max, @buffer, exception: false)
          else
            # We're most likely reading 4kiB or more, hence the read buffer will never be
            # embedded on any recent Ruby implementation, hence we can provide an empty
            # buffer, Ruby will take care of preallocating the required memory.
            read_buffer ||= "".b
            @io.read_nonblock([remaining, @chunk_size].max, read_buffer, exception: false)
          end

          case bytes
          when :wait_readable
            # Ref: https://github.com/redis-rb/redis-client/issues/190
            # SSLSocket always clear the provided buffer, even when it didn't
            # read anything. So we need to reset the offset accordingly.
            if empty_buffer && @buffer.empty?
              @offset -= buffer_size
            end

            read_timeout = clamp(@read_timeout, deadline)
            unless @io.to_io.wait_readable(read_timeout)
              check_deadline!(deadline)
              if !@blocking_reads && read_timeout == @read_timeout
                raise ReadTimeoutError, "Waited #{read_timeout} seconds"
              end
            end
          when :wait_writable
            # Ref: https://github.com/redis-rb/redis-client/issues/190
            # SSLSocket always clear the provided buffer, even when it didn't
            # read anything. So we need to reset the offset accordingly.
            if empty_buffer && @buffer.empty?
              @offset -= buffer_size
            end

            write_timeout = clamp(@write_timeout, deadline)
            unless @io.to_io.wait_writable(write_timeout)
              check_deadline!(deadline)
              raise(WriteTimeoutError, "Waited #{write_timeout} seconds") if write_timeout == @write_timeout
            end
          when nil
            raise EOFError
          else
            if empty_buffer
              @offset = start
              empty_buffer = false
              @buffer.force_encoding(ENCODING) unless @buffer.encoding == ENCODING
            else
              @buffer << bytes.force_encoding(ENCODING)
            end
            remaining -= bytes.bytesize
            if !strict || remaining <= 0
              read_buffer&.clear
              return
            end
          end
        end
      end

      # When the wait is shortened to the deadline, an early wakeup (seen on JRuby and
      # TruffleRuby) must wait again rather than raise a regular timeout.
      def clamp(timeout, deadline)
        return timeout unless deadline

        remaining = check_deadline!(deadline)
        timeout && timeout < remaining ? timeout : remaining
      end

      def check_deadline!(deadline)
        return Float::INFINITY if deadline.nil?

        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        raise DeadlineExceededError, "Deadline exceeded" if remaining <= 0.0

        remaining
      end
    end
  end
end
