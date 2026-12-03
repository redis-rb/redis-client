# frozen_string_literal: true

require "test_helper"

class RedisPooledClientTest < RedisClientTestCase
  include ClientTestHelper
  include RedisClientTests

  def test_checkout_timeout
    pool = RedisClient.config(**tcp_config).new_pool(size: 1, timeout: 0.01)
    Thread.new { pool.instance_variable_get(:@pool).checkout }.join

    error = assert_raises RedisClient::ConnectionError do
      pool.with {}
    end
    assert_includes error.message, "Couldn't checkout a connection in time: Waited 0.01 sec"
  end

  def test_deadline_caps_the_checkout
    pool = RedisClient.config(**tcp_config).new_pool(size: 1, timeout: 5)
    Thread.new { pool.instance_variable_get(:@pool).checkout }.join

    start = RedisClient.now
    assert_raises RedisClient::DeadlineExceededError do
      pool.with(deadline: 0.1) {}
    end
    assert_operator RedisClient.now - start, :<, 1
  end

  def test_deadline_includes_the_checkout_wait
    pool = RedisClient.config(**tcp_config, timeout: 5).new_pool(size: 1, timeout: 5)
    holder = Thread.new { pool.with { sleep 0.3 } }
    sleep 0.05 # let the holder check out the only connection

    start = RedisClient.now
    pool.with(deadline: 0.4) do |client|
      assert_raises RedisClient::DeadlineExceededError do
        client.call("BLPOP", "pooled-deadline-list", "1")
      end
    end
    assert_operator RedisClient.now - start, :<, 0.55
  ensure
    holder&.join
  end

  private

  def new_client(**overrides)
    RedisClient.config(**tcp_config.merge(overrides)).new_pool
  end
end
