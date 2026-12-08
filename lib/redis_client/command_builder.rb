# frozen_string_literal: true

class RedisClient
  module CommandBuilder
    extend self

    if Symbol.method_defined?(:name)
      def generate(args, kwargs = nil)
        args = args.to_a
        size = args.size
        command = Array.new(size)
        index = 0
        while index < size
          arg = args[index]
          case arg
          when String
            command[index] = arg
          when Symbol
            command[index] = arg.name
          when Integer, Float
            command[index] = arg.to_s
          else
            command = flatten_args(args)
            break
          end
          index += 1
        end

        if kwargs && !kwargs.empty?
          kwargs.each do |key, value|
            if value
              case value
              when true
                command << key.name
              when String
                command << key.name << value
              when Symbol
                command << key.name << value.name
              when Integer, Float
                command << key.name << value.to_s
              else
                raise TypeError, "Unsupported command argument type: #{value.class}"
              end
            end
          end
        end

        if command.empty?
          raise ArgumentError, "can't issue an empty redis command"
        end

        command
      end

      private def flatten_args(args)
        command = args.flat_map do |element|
          case element
          when Hash
            element.flatten
          else
            element
          end
        end

        command.map! do |element|
          case element
          when String
            element
          when Symbol
            element.name
          when Integer, Float
            element.to_s
          else
            raise TypeError, "Unsupported command argument type: #{element.class}"
          end
        end
      end
    else
      def generate(args, kwargs = nil)
        command = args.flat_map do |element|
          case element
          when Hash
            element.flatten
          else
            element
          end
        end

        kwargs&.each do |key, value|
          if value
            if value == true
              command << key.to_s
            else
              command << key.to_s << value
            end
          end
        end

        command.map! do |element|
          case element
          when String
            element
          when Integer, Float, Symbol
            element.to_s
          else
            raise TypeError, "Unsupported command argument type: #{element.class}"
          end
        end

        if command.empty?
          raise ArgumentError, "can't issue an empty redis command"
        end

        command
      end
    end
  end
end
