# frozen_string_literal: true

module Integrations
  module Fonoa
    module Taxes
      # Caches the Fonoa answer to a draft calculation, keyed on the request body, so current usage,
      # previews and draft invoices asking for the same taxes call Fonoa once a day at most.
      #
      # The body holds everything Fonoa taxes with (parties, currency, date, description and every line,
      # in order), so any change is a miss. A change of environment or API key saves the integration, which
      # changes its updated_at and so the key.
      #
      # The item ids are left out of the key: they don't affect taxes, and a draft refresh recreates the fees
      # with new ids. An answer is stored with the position of each item in the request instead of its id,
      # and a hit puts back the ids of the current request.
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

        # A refusal raises before this check, which only keeps an unexpected answer out of the cache.
        def cacheable?(calculation)
          calculation.is_a?(Hash)
        end

        def payload_digest
          Digest::SHA256.hexdigest(key_payload.to_json)
        end

        def key_payload
          transaction = payload[:transaction]

          payload.merge(transaction: transaction.merge(items: transaction[:items].map { |item| item.except(:id) }))
        end

        # Fonoa does not document the order of the items it answers, so they are matched on their id.
        def wrap(calculation, _computed_at)
          positions = request_item_ids.each_with_index.to_h

          replace_item_ids(super) { |id| positions[id.to_s] }
        end

        def unwrap(cached)
          replace_item_ids(super) { |position| request_item_ids[position] if position }
        end

        def request_item_ids
          @request_item_ids ||= payload[:transaction][:items].map { |item| item[:id].to_s }
        end

        # Returns a copy: the caller still maps the calculation it gave.
        def replace_item_ids(calculation)
          items = Array(calculation.dig("data", "result", "items")).map { |item| item.merge("id" => yield(item["id"])) }

          calculation.deep_merge("data" => {"result" => {"items" => items}})
        end
      end
    end
  end
end
