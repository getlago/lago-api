# frozen_string_literal: true

module Integrations
  module Fonoa
    module Taxes
      # Caches the Fonoa answer to a draft calculation, keyed on the request body, so current usage,
      # previews and draft invoices asking for the same taxes call Fonoa once a day at most.
      #
      # The body holds everything Fonoa taxes with (parties, currency, date, description and every line),
      # so any change is a miss. A change of environment or API key saves the integration, which changes
      # its updated_at and so the key.
      class DraftTaxesCacheService < TaxProviders::DraftTaxesCacheService
        private

        def provider
          "fonoa"
        end

        def cache_key_version
          "1"
        end

        def ttl_variable
          "LAGO_FONOA_DRAFT_TAXES_CACHE_TTL_SECONDS"
        end

        # Only a calculation is stored: the caller returns nil for a refusal.
        def cacheable?(calculation)
          calculation.is_a?(Hash)
        end

        def payload_digest
          Digest::SHA256.hexdigest(payload.to_json)
        end
      end
    end
  end
end
