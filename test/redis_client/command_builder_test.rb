# frozen_string_literal: true

require "test_helper"

class RedisClient
  class CommandBuilderTest < RedisClientTestCase
    def test_positional
      assert_equal ["a", "b", "c"], call("a", "b", "c")
    end

    def test_array
      assert_equal ["a", "b", "c"], call("a", ["b", "c"])
    end

    def test_hash
      assert_equal ["a", "b", "c"], call("a", { "b" => "c" })
    end

    def test_symbol
      assert_equal ["a", "b", "c", "d"], call(:a, { b: :c }, :d)
    end

    def test_numeric
      assert_equal ["1", "2.3"], call(1, 2.3)
    end

    def test_kwargs_boolean
      assert_equal ["withscores"], call(ttl: nil, ex: false, withscores: true)
    end

    def test_kwargs_values
      assert_equal ["ttl", "42"], call(ttl: 42)
    end

    def test_nil_kwargs
      assert_equal ["a", "b", "c"], CommandBuilder.generate(%i(a b c))
    end

    def test_positional_with_kwargs
      assert_equal(
        ["SET", "k", "v", "ex", "60", "nx", "mode", "fast", "ratio", "1.5"],
        call("SET", "k", "v", ex: 60, nx: true, xx: false, px: nil, mode: :fast, ratio: 1.5),
      )
    end

    def test_empty_command
      assert_raises ArgumentError do
        call
      end

      assert_raises ArgumentError do
        call(ex: false, px: nil)
      end
    end

    def test_unsupported_type
      assert_raises TypeError do
        call("SET", Object.new)
      end

      assert_raises TypeError do
        call("SET", "k", ex: Object.new)
      end

      assert_raises TypeError do
        call("SET", "k", ex: [1, 2])
      end
    end

    def test_to_ary_and_enumerable
      custom = Struct.new(:items) do
        def to_ary
          items
        end
      end
      assert_equal ["a", "b", "c"], call("a", custom.new(["b", :c]))
      assert_equal ["a", "b"], CommandBuilder.generate(["a", "b"].each)
    end

    private

    def call(*args, **kwargs)
      CommandBuilder.generate(args, kwargs)
    end
  end
end
