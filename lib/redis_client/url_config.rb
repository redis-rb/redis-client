# frozen_string_literal: true

require "uri"

class RedisClient
  class URLConfig
    attr_reader :url, :uri

    def initialize(url)
      @url = url
      @uri = parse_url(url)
      @unix = false
      @ssl = false
      case uri.scheme
      when "redis"
        # expected
      when "rediss"
        @ssl = true
      when "unix", nil
        @unix = true
      else
        uri = @uri
        if uri.password
          uri = uri.dup
          uri.password = 'REDACTED'
        end
        raise ArgumentError, "Unknown URL scheme: #{uri.to_s.inspect}"
      end
    end

    def ssl?
      @ssl
    end

    def db
      unless @unix
        db_path = uri.path&.delete_prefix("/")
        return Integer(db_path) if db_path && !db_path.empty?
      end

      unless uri.query.nil? || uri.query.empty?
        _, db_query = URI.decode_www_form(uri.query).find do |key, _|
          key == "db"
        end
        return Integer(db_query) if db_query && !db_query.empty?
      end
    end

    def username
      return unless uri.password && !uri.user.empty?

      # Redis usernames can't contain spaces, so unlike in the password a "+"
      # is kept as is rather than decoded as a space.
      URI.decode_www_form_component(uri.user.gsub("+", "%2B"))
    end

    def password
      if uri.user && !uri.password
        URI.decode_www_form_component(uri.user)
      elsif uri.user && uri.password
        URI.decode_www_form_component(uri.password)
      end
    end

    def host
      return if uri.host.nil? || uri.host.empty?

      uri.host.sub(/\A\[(.*)\]\z/, '\1')
    end

    def path
      if @unix
        File.join(*[uri.host, uri.path].compact)
      end
    end

    def port
      return unless uri.port

      Integer(uri.port)
    end

    private

    def parse_url(url)
      URI(url)
    rescue URI::InvalidURIError => error
      error.message.sub!(%r{//(.*)@}, "//REDACTED@")
      raise
    end
  end
end
