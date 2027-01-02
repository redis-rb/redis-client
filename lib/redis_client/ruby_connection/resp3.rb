# frozen_string_literal: true

class RedisClient
  module RESP3
    module_function

    Error = Class.new(RedisClient::Error)
    UnknownType = Class.new(Error)
    SyntaxError = Class.new(Error)

    EOL = "\r\n".b.freeze
    EOL_SIZE = EOL.bytesize
    DUMP_TYPES = {
      String => :dump_string,
      Symbol => :dump_symbol,
      Integer => :dump_numeric,
      Float => :dump_numeric,
    }.freeze
    INTEGER_RANGE = ((((2**64) / 2) * -1)..(((2**64) / 2) - 1)).freeze

    INTEGER_LINES = Array.new(128) { |i| "#{i}\r\n".b.freeze }.freeze
    private_constant :INTEGER_LINES

    if String.method_defined?(:append_as_bytes) # Ruby 3.4+
      def dump(command, buffer = nil)
        buffer ||= new_buffer
        start = buffer.bytesize
        size = command.size
        buffer.append_as_bytes("*", INTEGER_LINES[size] || "#{size}\r\n")
        index = 0
        while index < size
          element = command[index]
          if element.is_a?(String)
            bytesize = element.bytesize
            buffer.append_as_bytes("$", INTEGER_LINES[bytesize] || "#{bytesize}\r\n", element, EOL)
          else
            buffer.bytesplice(start, buffer.bytesize - start, "")
            return dump_flattened(command, buffer)
          end
          index += 1
        end
        buffer
      end
    else
      def dump(command, buffer = nil)
        buffer ||= new_buffer
        start = buffer.bytesize
        size = command.size
        buffer << "*" << (INTEGER_LINES[size] || "#{size}\r\n")
        index = 0
        while index < size
          element = command[index]
          if element.is_a?(String)
            bytesize = element.bytesize
            element = element.b unless element.ascii_only?
            buffer << "$" << (INTEGER_LINES[bytesize] || "#{bytesize}\r\n") << element << EOL
          else
            buffer.replace(buffer.byteslice(0, start))
            return dump_flattened(command, buffer)
          end
          index += 1
        end
        buffer
      end
    end

    def dump_flattened(command, buffer)
      command = command.flat_map do |element|
        case element
        when Hash
          element.flatten
        else
          element
        end
      end
      dump_array(command, buffer)
    end

    def load(io, deadline = nil)
      parse(io, deadline)
    end

    def new_buffer
      String.new(capacity: 127)
    end

    def dump_any(object, buffer)
      method = DUMP_TYPES.fetch(object.class) do |unexpected_class|
        if superclass = DUMP_TYPES.keys.find { |t| t > unexpected_class }
          DUMP_TYPES[superclass]
        else
          raise TypeError, "Unsupported command argument type: #{unexpected_class}"
        end
      end
      send(method, object, buffer)
    end

    def dump_array(array, buffer)
      size = array.size
      buffer << "*" << (INTEGER_LINES[size] || "#{size}\r\n")
      array.each do |item|
        dump_any(item, buffer)
      end
      buffer
    end

    def dump_numeric(numeric, buffer)
      dump_string(numeric.to_s, buffer)
    end

    if String.method_defined?(:append_as_bytes) # Ruby 3.4+
      def dump_string(string, buffer)
        bytesize = string.bytesize
        buffer.append_as_bytes("$", INTEGER_LINES[bytesize] || "#{bytesize}\r\n", string, EOL)
      end
    else
      def dump_string(string, buffer)
        bytesize = string.bytesize
        string = string.b unless string.ascii_only?
        buffer << "$" << (INTEGER_LINES[bytesize] || "#{bytesize}\r\n") << string << EOL
      end
    end

    if Symbol.method_defined?(:name)
      def dump_symbol(symbol, buffer)
        dump_string(symbol.name, buffer)
      end
    else
      def dump_symbol(symbol, buffer)
        dump_string(symbol.to_s, buffer)
      end
    end

    def parse(io, deadline)
      type = io.getbyte(deadline)
      if type == 36 # '$'.ord
        parse_blob(io, deadline)
      elsif type == 42 # '*'.ord
        parse_array(io, deadline)
      elsif type == 58 # ':'.ord
        parse_integer(io, deadline)
      elsif type == 43 # '+'.ord
        parse_string(io, deadline)
      elsif type == 37 # '%'.ord
        parse_map(io, deadline)
      elsif type == 95 # '_'.ord
        parse_null(io, deadline)
      elsif type == 45 # '-'.ord
        parse_error(io, deadline)
      elsif type == 33 # '!'.ord
        parse_blob_error(io, deadline)
      elsif type == 44 # ','.ord
        parse_double(io, deadline)
      elsif type == 35 # '#'.ord
        parse_boolean(io, deadline)
      elsif type == 126 # '~'.ord
        parse_set(io, deadline)
      elsif type == 62 # '>'.ord
        parse_array(io, deadline)
      elsif type == 61 # '='.ord
        parse_verbatim_string(io, deadline)
      elsif type == 40 # '('.ord
        parse_big_integer(io, deadline)
      elsif type.nil?
        raise SyntaxError, "Unexpected end of stream"
      else
        raise UnknownType, "Unknown sigil type: #{type.chr.inspect}"
      end
    end

    def parse_string(io, deadline)
      str = io.gets_chomp(deadline)
      str.force_encoding(Encoding::BINARY) unless str.valid_encoding?
      str.freeze
    end

    def parse_error(io, deadline)
      CommandError.parse(parse_string(io, deadline))
    end

    # Blob errors carry the message as a bulk string, so it may contain
    # CRLF. Like simple errors, they are returned as a CommandError for
    # the caller to raise, with the error code mapped the same way.
    def parse_blob_error(io, deadline)
      CommandError.parse(parse_blob(io, deadline))
    end

    def parse_boolean(io, deadline)
      case value = io.gets_chomp(deadline)
      when "t"
        true
      when "f"
        false
      else
        raise SyntaxError, "Expected `t` or `f` after `#`, got: #{value}"
      end
    end

    def parse_array(io, deadline)
      parse_sequence(io, io.gets_integer(deadline), deadline)
    end

    def parse_set(io, deadline)
      parse_sequence(io, io.gets_integer(deadline), deadline)
    end

    if Hash.new(capacity: 1).default.nil? # Ruby 3.4+
      def parse_map(io, deadline)
        size = io.gets_integer(deadline)
        hash = Hash.new(capacity: size)
        size.times do
          hash[parse(io, deadline).freeze] = parse(io, deadline)
        end
        hash
      end
    else
      def parse_map(io, deadline)
        hash = {}
        io.gets_integer(deadline).times do
          hash[parse(io, deadline).freeze] = parse(io, deadline)
        end
        hash
      end
    end

    def parse_sequence(io, size, deadline)
      return if size < 0 # RESP2 nil

      array = Array.new(size)
      size.times do |index|
        array[index] = parse(io, deadline)
      end
      array
    end

    def parse_integer(io, deadline)
      io.gets_signed_integer(deadline)
    end

    def parse_big_integer(io, deadline)
      Integer(io.gets_chomp(deadline), 10)
    end

    def parse_double(io, deadline)
      case value = io.gets_chomp(deadline)
      when "nan"
        Float::NAN
      when "inf"
        Float::INFINITY
      when "-inf"
        -Float::INFINITY
      else
        Float(value)
      end
    end

    def parse_null(io, deadline)
      io.skip(EOL_SIZE, deadline)
      nil
    end

    def parse_blob(io, deadline)
      bytesize = io.gets_integer(deadline)
      return if bytesize < 0 # RESP2 nil type

      str = io.read_chomp(bytesize, deadline)
      str.force_encoding(Encoding::BINARY) unless str.valid_encoding?
      str
    end

    def parse_verbatim_string(io, deadline)
      blob = parse_blob(io, deadline)
      blob.byteslice(4..-1)
    end
  end
end
