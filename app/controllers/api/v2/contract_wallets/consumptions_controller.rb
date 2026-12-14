# frozen_string_literal: true

module Api
  module V2
    module ContractWallets
      class ConsumptionsController < Api::V2::BaseController
        include Api::RequiresCatalogWallets
        include Api::V2::ContractLookup

        FILTERS = %i[wallet_transaction_id invoice_id].freeze

        cursor_paginated_index(CatalogWalletConsumption)
        date_range_filtered_index(:created_at)
        serializable_with ::V2::ContractWalletConsumptionSerializer, root: :wallet_consumption

        before_action :ensure_contract_wallet

        def index
          result = ::ContractWalletConsumptionsQuery.call(
            organization: current_organization,
            pagination: cursor,
            filters: {contract_wallet_id: contract_wallet.id, **index_filters, **date_range_filters}
          )

          if result.success?
            render_wallet_consumptions(result.wallet_consumptions.preload(::V2::ContractWalletConsumptionSerializer::PRELOADS))
          else
            render_error_response(result)
          end
        end

        private

        def ensure_contract_wallet
          not_found_error(resource: "contract_wallet") unless contract_wallet
        end

        def contract_wallet
          return @contract_wallet if defined?(@contract_wallet)

          @contract_wallet = find_contract(params[:contract_external_id])&.wallets&.find_by(code: params[:wallet_code])
        end

        # Read raw rather than permitted, so that a list or an object is a `value_is_invalid` error, not an
        # ignored filter.
        def index_filters
          FILTERS.index_with { params[it] }
        end

        def resource_name
          "contract_wallet"
        end
      end
    end
  end
end
