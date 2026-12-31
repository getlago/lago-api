# frozen_string_literal: true

require "net/http/post/multipart"
require "event_stream_parser"
require "openssl"

module LagoHttpClient
  class Client
    RESPONSE_SUCCESS_CODES = [200, 201, 202, 204].freeze
    MAX_RETRIES_ATTEMPTS = 3
    RETRYABLE_HTTP_STATUSES = [500, 502, 503, 504].freeze
    TRANSIENT_ERROR_CLASSES = [
      OpenSSL::SSL::SSLError,
      Net::OpenTimeout,
      Net::ReadTimeout,
      EOFError,
      Errno::ECONNRESET,
      Errno::ECONNREFUSED,
      Errno::ETIMEDOUT,
      Errno::EHOSTUNREACH,
      # A failed DNS lookup (Socket::ResolutionError included): no byte was sent.
      SocketError
    ].freeze
    RETRY_BACKOFF_RANGE = (0.25..0.5)
    # No byte was sent when connecting fails this way, so the next address cannot receive the request twice.
    CONNECT_FALLBACK_ERRORS = [Errno::ENETUNREACH, Errno::EHOSTUNREACH, Errno::EADDRNOTAVAIL, Errno::ECONNREFUSED].freeze

    attr_reader :uri, :retries_on, :retry_on_transient_errors, :block_private_addresses, :max_response_bytes

    # `max_response_bytes` limits the response body once decompressed, whatever the status. Over it, the request raises
    # a ResponseTooLargeError. It does not apply to `post_with_stream`, which never holds the whole body.
    def initialize(
      url,
      open_timeout: nil,
      read_timeout: nil,
      write_timeout: nil,
      max_retries: nil,
      retries_on: [],
      retry_on_transient_errors: false,
      block_private_addresses: false,
      max_response_bytes: nil
    )
      @uri = URI(url)
      @open_timeout = open_timeout
      @read_timeout = read_timeout
      @write_timeout = write_timeout
      @max_retries = max_retries
      @http_client = build_http_client(uri.host)
      @retries_on = retries_on
      @retry_on_transient_errors = retry_on_transient_errors
      @block_private_addresses = block_private_addresses
      @max_response_bytes = max_response_bytes
    end

    def post(body, headers)
      req = Net::HTTP::Post.new(uri.request_uri, "Content-Type" => "application/json")

      headers.each do |header|
        key = header.keys.first
        value = header[key]
        req[key] = value
      end

      req.body = body.to_json
      response = request(req)

      JSON.parse(response.body.presence || "{}")
    rescue JSON::ParserError
      response.body.presence || "{}"
    end

    def post_with_response(body, headers)
      req = Net::HTTP::Post.new(uri.request_uri, "Content-Type" => "application/json")

      headers.keys.each do |key|
        req[key] = headers[key]
      end

      req.body = body.to_json
      request(req)
    end

    def put_with_response(body, headers)
      req = Net::HTTP::Put.new(uri.request_uri, "Content-Type" => "application/json")

      headers.keys.each do |key|
        req[key] = headers[key]
      end

      req.body = body.to_json
      request(req)
    end

    def patch_with_response(body, headers)
      req = Net::HTTP::Patch.new(uri.request_uri, "Content-Type" => "application/json")

      headers.keys.each do |key|
        req[key] = headers[key]
      end

      req.body = body.to_json
      request(req)
    end

    def post_multipart_file(params = {})
      req = Net::HTTP::Post::Multipart.new(
        uri.path,
        params
      )

      request(req)
    end

    def post_url_encoded(params, headers)
      encoded_form = URI.encode_www_form(params)

      req = Net::HTTP::Post.new(uri.request_uri, "Content-Type" => "application/x-www-form-urlencoded")
      headers.keys.each do |key|
        req[key] = headers[key]
      end

      response = request(req, encoded_form)
      JSON.parse(response.body.presence || "{}")
    end

    def post_with_stream(body, headers = {}, &block)
      req = Net::HTTP::Post.new(uri.request_uri, {"Content-Type" => "application/json"}.merge(headers))
      req.body = body.to_json

      parser = EventStreamParser::Parser.new

      with_pinned_addresses(req) do
        http_client.start do |http|
          http.request(req) do |response|
            raise_error(response) unless RESPONSE_SUCCESS_CODES.include?(response.code.to_i)

            response.read_body do |chunk|
              parser.feed(chunk) do |type, data, id, reconnection_time|
                yield(type, data, id, reconnection_time) if block_given?
              end
            end
          end
        end
      end
    end

    # With `json: false`, returns the raw Net::HTTP response instead of the parsed body.
    def get(headers: {}, params: nil, body: nil, content_type: nil, json: true)
      path = params ? "#{uri.path}?#{URI.encode_www_form(params)}" : uri.path
      req = Net::HTTP::Get.new(path)

      if body.present?
        req["Content-Type"] = content_type if content_type
        req.body = if content_type == "application/json"
          body.to_json
        else
          URI.encode_www_form(body)
        end
      end

      headers.keys.each do |key|
        req[key] = headers[key]
      end

      response = request(req)
      return response unless json

      JSON.parse(response.body.presence || "{}")
    end

    def delete(headers: {}, params: nil)
      path = params ? "#{uri.path}?#{URI.encode_www_form(params)}" : uri.path
      req = Net::HTTP::Delete.new(path)

      headers.keys.each do |key|
        req[key] = headers[key]
      end

      request(req)
    end

    private

    attr_reader :http_client, :open_timeout, :read_timeout, :write_timeout, :max_retries

    def build_http_client(address)
      client = Net::HTTP.new(address, uri.port)
      client.open_timeout = open_timeout if open_timeout.present?
      client.read_timeout = read_timeout if read_timeout.present?
      client.write_timeout = write_timeout if write_timeout.present?
      client.max_retries = max_retries if max_retries.present?
      client.use_ssl = true if uri.scheme == "https"
      client
    end

    def raise_error(response)
      raise(
        ::LagoHttpClient::HttpError.new(response.code, response.body, uri, response_headers: response.each_header.to_h)
      )
    end

    # Resolving on every attempt and connecting to the checked IP defeats DNS rebinding,
    # while the hostname is still used for SNI, certificate verification and the Host header.
    def resolved_addresses
      if block_private_addresses && AddressGuard.enabled?
        AddressGuard.resolve!(uri.hostname)
      end
    end

    # Connecting by host name tried each resolved address, so the pinned connection does the same,
    # only with the addresses of this check.
    def with_pinned_addresses(req)
      addresses = resolved_addresses
      return yield if addresses.nil?

      last_error = nil
      addresses.each do |address|
        pin_address(req, address)
        return yield
      rescue *CONNECT_FALLBACK_ERRORS => e
        last_error = e
      end

      raise last_error
    end

    def pin_address(req, address)
      if http_client.use_ssl?
        http_client.ipaddr = address
      else
        # An HTTP proxy ignores ipaddr and resolves the request-line host itself, so plain HTTP targets the IP.
        req["Host"] = uri.authority
        @http_client = build_http_client(address)
      end
    end

    def request(req, params = nil)
      attempt = 0

      begin
        attempt += 1
        response = with_pinned_addresses(req) { send_request(req, params) }
        raise_error(response) unless RESPONSE_SUCCESS_CODES.include?(response.code.to_i)
        response
      rescue => e
        if retryable?(e) && attempt < MAX_RETRIES_ATTEMPTS
          backoff
          retry
        end

        raise
      end
    end

    def send_request(req, params)
      if max_response_bytes
        http_client.request(req, params) { |response| read_limited_body(response) }
      else
        http_client.request(req, params)
      end
    end

    # Net::HTTP yields the decompressed body in small chunks, and closes the connection when the block raises.
    def read_limited_body(response)
      body = +""

      response.read_body do |chunk|
        raise ResponseTooLargeError, max_response_bytes if body.bytesize + chunk.bytesize > max_response_bytes

        body << chunk
      end

      response.body = body
    end

    # An error is retryable when its class was explicitly opted in through
    # `retries_on:`, or when `retry_on_transient_errors` is enabled and the error
    # is a known transient failure (a connection-level exception or a transient
    # HTTP status such as 502/503).
    def retryable?(error)
      return true if retries_on.include?(error.class)
      return false unless retry_on_transient_errors

      transient_exception?(error) || transient_http_error?(error)
    end

    def transient_exception?(error)
      TRANSIENT_ERROR_CLASSES.any? { |klass| error.is_a?(klass) }
    end

    def transient_http_error?(error)
      error.is_a?(::LagoHttpClient::HttpError) && RETRYABLE_HTTP_STATUSES.include?(error.error_code.to_i)
    end

    def backoff
      sleep(rand(RETRY_BACKOFF_RANGE))
    end
  end
end
