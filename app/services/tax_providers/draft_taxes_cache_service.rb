# frozen_string_literal: true

module TaxProviders
  # Caches the answer of a tax provider to a draft tax request, keyed on the request itself.
  #
  # A subclass says which provider it caches, which environment variable sets its TTL, how the
  # request is digested into the key, which answers are stored and how a stored answer is read back.
  #
  # The provider can change taxes on its own side (a new registration, an exemption certificate, a
  # rate update), which Lago can't see. The TTL bounds how long a draft can lag behind such a
  # change.
  #
  # Some invoices are taxed with a draft call and keep those taxes once finalized, so they can lag
  # too: gated subscription invoices, credit purchases and regenerated advance charges invoices.
  class DraftTaxesCacheService < CacheService
    DEFAULT_TTL = 1.day

    def initialize(integration:, payload:)
      @integration = integration
      @payload = payload

      super(expires_in: ttl)
    end

    # NOTE: A zero TTL turns the cache off entirely, reads included, so entries written before
    #       it was disabled stop being served right away.
    def call
      return yield unless expires_in > 0

      super do
        track(:miss)
        yield
      end
    end

    # Returns the cached answer, or nil, without calling the provider nor storing anything.
    def read
      return unless expires_in > 0

      cached = Rails.cache.read(cache_key)
      unwrap(cached) if cached
    end

    def cache_key
      [
        "#{provider}-draft-taxes",
        cache_key_version,
        integration.id,
        integration.updated_at.utc.iso8601(6),
        payload_digest
      ].join("/")
    end

    private

    attr_reader :integration, :payload

    # The provider name, used in the cache key and the metrics.
    def provider
      raise NotImplementedError
    end

    # IMPORTANT: bump the version when the key or the stored value changes, so old entries are ignored.
    def cache_key_version
      raise NotImplementedError
    end

    # The environment variable that holds the TTL in seconds.
    def ttl_variable
      raise NotImplementedError
    end

    def payload_digest
      raise NotImplementedError
    end

    def cacheable?(_answer)
      raise NotImplementedError
    end

    def unwrap(cached)
      track(:hit)
      cached.deep_dup
    end

    def ttl
      value = ENV[ttl_variable]
      value.present? ? value.to_i.seconds : DEFAULT_TTL
    end

    def track(outcome)
      Yabeda.tax_providers.draft_taxes_cache_total.increment({provider:, outcome:})
    end
  end
end
