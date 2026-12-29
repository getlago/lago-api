# frozen_string_literal: true

module Integrations
  module Fonoa
    module Taxes
      # Caches the Fonoa answer to a draft calculation, keyed on the request body, so current usage,
      # previews and draft invoices asking for the same taxes call Fonoa once a day at most.
      #
      # The body holds everything Fonoa taxes with (parties, currency, date, description and every line),
      # so any change is a miss. The integration settings and its base URL are in the key too: a switch
      # between the sandbox and the production environment never serves the other one's answer.
      class DraftTaxesCacheService < Integrations::Aggregator::Taxes::Invoices::DraftTaxesCacheService
        # IMPORTANT: bump when the key or the stored value changes, so old entries are ignored.
        CACHE_KEY_VERSION = "1"
        CACHE_KEY_PREFIX = "fonoa-draft-taxes"
        PROVIDER = "fonoa"
        TTL_VARIABLE = "LAGO_FONOA_DRAFT_TAXES_CACHE_TTL_SECONDS"

        def cache_key
          [super, settings_digest].join("/")
        end

        private

        # Only a calculation is stored: the caller returns nil for a refusal.
        def cacheable?(calculation)
          calculation.is_a?(Hash)
        end

        def unwrap(cached)
          track(:hit)
          cached.deep_dup
        end

        def payload_digest
          Digest::SHA256.hexdigest(payload.to_json)
        end

        def settings_digest
          Digest::SHA256.hexdigest({settings: integration.settings, base_url: integration.base_url}.to_json)
        end
      end
    end
  end
end
