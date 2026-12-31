# frozen_string_literal: true

module Auth
  # Discovery and signing keys of an identity provider, cached. Create one instance per callback: it holds the time
  # limit shared by all the requests of that callback.
  class SsoProviderKeys
    include Auth::SsoProviderRequests

    # Seconds, for all the requests of one callback.
    REQUESTS_TIME_LIMIT = 2
    CONNECTION_TIMEOUT = 1
    # Shorter than for the keys: a new kid triggers a request for the keys, but nothing does it for a new issuer.
    DISCOVERY_CACHE_DURATION = 1.hour
    KEYS_CACHE_DURATION = 24.hours
    REFETCH_INTERVAL = 1.minute

    DISCOVERY_CACHE_PREFIX = "sso_provider_discovery/v1"
    KEYS_CACHE_PREFIX = "sso_provider_keys/v1"
    KEYS_REFETCH_CACHE_PREFIX = "sso_provider_keys_refetch/v1"

    DISCOVERY_FIELDS = %w[issuer jwks_uri].freeze
    KEY_FIELDS = %w[kid kty n e use issuer].freeze
    REQUIRED_KEY_FIELDS = %w[kid n e].freeze

    # Well above what a provider publishes. They bound the cached entries and the signature checks of a callback.
    MAX_DOCUMENT_BYTES = 512.kilobytes
    MAX_KEYS = 100
    MAX_KEYS_PER_KID = 10
    MODULUS_BITS = 2048..4096
    EXPONENT_BITS = 1..32

    def initialize(sso_integration)
      @sso_integration = sso_integration
    end

    # Returns the issuer and the jwks_uri, or nil when they are unavailable.
    def discovery(url)
      Rails.cache.read(cache_key(DISCOVERY_CACHE_PREFIX, url)) || fetch_discovery(url)
    end

    # Returns the keys with this kid, [] when there is none, or nil when the keys are unavailable.
    def signing_keys(url, kid:)
      cached_keys = Rails.cache.read(cache_key(KEYS_CACHE_PREFIX, url))
      return select_keys(fetch_keys(url), kid) if cached_keys.nil?

      matching_keys = select_keys(cached_keys, kid)

      if matching_keys.empty? && refetch_allowed?(url)
        select_keys(refetch_keys(url), kid)
      else
        matching_keys
      end
    end

    private

    attr_reader :sso_integration

    def select_keys(keys, kid)
      keys&.select { |key| key["kid"] == kid }
    end

    # The provider may have rotated its keys, but tokens with made-up kids must not trigger a request each.
    def refetch_allowed?(url)
      !Rails.cache.exist?(cache_key(KEYS_REFETCH_CACHE_PREFIX, url))
    end

    # A failed request does not count: the next login must be able to get the rotated keys.
    def refetch_keys(url)
      keys = fetch_keys(url)
      return if keys.nil?

      Rails.cache.write(cache_key(KEYS_REFETCH_CACHE_PREFIX, url), 1, expires_in: REFETCH_INTERVAL)
      keys
    end

    def fetch_discovery(url)
      discovery = sso_provider_request("discovery") { discovery_fields(get_document(url)) }
      return if discovery.nil?

      Rails.cache.write(cache_key(DISCOVERY_CACHE_PREFIX, url), discovery, expires_in: DISCOVERY_CACHE_DURATION)
      discovery
    end

    def fetch_keys(url)
      document = sso_provider_request("keys") { {"keys" => usable_keys(get_document(url))} }
      return if document.nil?

      Rails.cache.write(cache_key(KEYS_CACHE_PREFIX, url), document["keys"], expires_in: KEYS_CACHE_DURATION)
      document["keys"]
    end

    def discovery_fields(document)
      fields = document.slice(*DISCOVERY_FIELDS)
      raise JSON::ParserError unless DISCOVERY_FIELDS.all? { |name| fields[name].is_a?(String) && fields[name].present? }

      parse_https_url(fields["jwks_uri"])
      fields
    end

    def usable_keys(document)
      keys = document["keys"]
      raise JSON::ParserError unless keys.is_a?(Array) && keys.size <= MAX_KEYS

      keys = keys.select { |key| usable_key?(key) }

      if keys.empty?
        raise JSON::ParserError
      else
        keys_by_kid = keys.map { |key| key.slice(*KEY_FIELDS) }.group_by { |key| key["kid"] }
        keys_by_kid.values.flat_map { |same_kid_keys| same_kid_keys.first(MAX_KEYS_PER_KID) }
      end
    end

    def usable_key?(key)
      key.is_a?(Hash) &&
        REQUIRED_KEY_FIELDS.all? { |name| key[name].is_a?(String) } &&
        key["kty"] == "RSA" &&
        [nil, "sig"].include?(key["use"]) &&
        MODULUS_BITS.cover?(bit_length(key["n"])) &&
        EXPONENT_BITS.cover?(bit_length(key["e"]))
    end

    # Returns 0 for a value that is not valid base64url.
    def bit_length(value)
      OpenSSL::BN.new(Base64.urlsafe_decode64(value), 2).num_bits
    rescue ArgumentError
      0
    end

    def get_document(url)
      uri = parse_https_url(url)
      # Client#get ignores the query string of the url.
      params = URI.decode_www_form(uri.query) if uri.query
      remaining_time = remaining_requests_time
      # Timeout.timeout(0) would mean no limit.
      raise Timeout::Error unless remaining_time.positive?

      client = LagoHttpClient::Client.new(
        url,
        open_timeout: CONNECTION_TIMEOUT,
        read_timeout: CONNECTION_TIMEOUT,
        write_timeout: CONNECTION_TIMEOUT,
        max_retries: 0,
        max_response_bytes: MAX_DOCUMENT_BYTES,
        block_private_addresses: true
      )
      # Only the HTTP call: interrupting a cache or database call can corrupt its pooled connection.
      # Without the error class, Net::HTTP does not close a connection interrupted during its TLS handshake.
      document = Timeout.timeout(remaining_time, Timeout::Error) { client.get(params:) }

      if document.is_a?(Hash)
        document
      else
        raise JSON::ParserError
      end
    end

    def remaining_requests_time
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @requests_deadline ||= now + REQUESTS_TIME_LIMIT
      @requests_deadline - now
    end

    def parse_https_url(url)
      uri = URI.parse(url)

      if uri.is_a?(URI::HTTPS) && uri.host.present? && uri.path.present? && uri.userinfo.nil?
        uri
      else
        raise LagoHttpClient::BlockedAddressError, uri.host
      end
    rescue URI::Error
      raise JSON::ParserError
    end

    def cache_key(prefix, url)
      "#{prefix}/#{Digest::SHA256.hexdigest(url)}"
    end
  end
end
