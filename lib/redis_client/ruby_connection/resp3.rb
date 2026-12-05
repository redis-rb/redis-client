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
          elsif element.is_a?(Integer) || element.is_a?(Float)
            dump_numeric(element, buffer)
          elsif element.is_a?(Symbol)
            dump_symbol(element, buffer)
          elsif element.is_a?(Hash) || element.is_a?(Array) || element.respond_to?(:to_ary)
            buffer.bytesplice(start, buffer.bytesize - start, "")
            return dump_flattened(command, buffer)
          else
            dump_any(element, buffer)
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
          elsif element.is_a?(Integer) || element.is_a?(Float)
            dump_numeric(element, buffer)
          elsif element.is_a?(Symbol)
            dump_symbol(element, buffer)
          elsif element.is_a?(Hash) || element.is_a?(Array) || element.respond_to?(:to_ary)
            buffer.replace(buffer.byteslice(0, start))
            return dump_flattened(command, buffer)
          else
            dump_any(element, buffer)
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

    def load(io)
      parse(io)
    end

    def new_buffer
      String.new(encoding: Encoding::BINARY, capacity: 127)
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

    def parse(io)
      type = io.getbyte
      if type == 35 # '#'.ord
        parse_boolean(io)
      elsif type == 36 # '$'.ord
        parse_blob(io)
      elsif type == 43 # '+'.ord
        parse_string(io)
      elsif type == 61 # '='.ord
        parse_verbatim_string(io)
      elsif type == 45 # '-'.ord
        parse_error(io)
      elsif type == 58 # ':'.ord
        parse_integer(io)
      elsif type == 40 # '('.ord
        parse_big_integer(io)
      elsif type == 44 # ','.ord
        parse_double(io)
      elsif type == 95 # '_'.ord
        parse_null(io)
      elsif type == 42 # '*'.ord
        parse_array(io)
      elsif type == 37 # '%'.ord
        parse_map(io)
      elsif type == 126 # '~'.ord
        parse_set(io)
      elsif type == 62 # '>'.ord
        parse_array(io)
      elsif type.nil?
        raise SyntaxError, "Unexpected end of stream"
      else
        raise UnknownType, "Unknown sigil type: #{type.chr.inspect}"
      end
    end

    def parse_string(io)
      str = io.gets_chomp
      str.force_encoding(Encoding::BINARY) unless str.valid_encoding?
      str.freeze
    end

    def parse_error(io)
      CommandError.parse(parse_string(io))
    end

    def parse_boolean(io)
      case value = io.gets_chomp
      when "t"
        true
      when "f"
        false
      else
        raise SyntaxError, "Expected `t` or `f` after `#`, got: #{value}"
      end
    end

    def parse_array(io)
      parse_sequence(io, io.gets_integer)
    end

    def parse_set(io)
      parse_sequence(io, io.gets_integer)
    end

    def parse_map(io)
      hash = {}
      io.gets_integer.times do
        hash[parse(io).freeze] = parse(io)
      end
      hash
    end

    def parse_sequence(io, size)
      return if size < 0 # RESP2 nil

      array = Array.new(size)
      size.times do |index|
        array[index] = parse(io)
      end
      array
    end

    def parse_integer(io)
      io.gets_signed_integer
    end

    def parse_big_integer(io)
      Integer(io.gets_chomp, 10)
    end

    def parse_double(io)
      case value = io.gets_chomp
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

    def parse_null(io)
      io.skip(EOL_SIZE)
      nil
    end

    def parse_blob(io)
      bytesize = io.gets_integer
      return if bytesize < 0 # RESP2 nil type

      str = io.read_chomp(bytesize)
      str.force_encoding(Encoding::BINARY) unless str.valid_encoding?
      str
    end

    def parse_verbatim_string(io)
      blob = parse_blob(io)
      blob.byteslice(4..-1)
    end
  end
end
