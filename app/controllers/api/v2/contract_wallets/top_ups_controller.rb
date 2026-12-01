# frozen_string_literal: true

module Api
  module V2
    module ContractWallets
      class TopUpsController < Api::V2::BaseController
        include Api::RequiresCatalogWallets
        include Api::V2::ContractLookup
        include Api::CatalogWalletParams

        PARAMS = %i[credit_amount purchase_amount_cents priority ignore_top_up_limits idempotency_key].freeze

        serializable_with ::V2::ContractWalletTransactionSerializer, root: :wallet_transaction
        filter_audit_log_params! :idempotency_key

        before_action :ensure_contract_wallet

        def create
          result = ::ContractWallets::TopUpService.call(
            contract_wallet:,
            params: top_up_params
          )

          if result.success?
            render_wallet_transaction(result.wallet_transaction)
          else
            render_error_response(result)
          end
        end

        private

        def ensure_contract_wallet
          not_found_error(resource: "contract_wallet") unless contract_wallet
        end

        def contract_wallet
          if defined?(@contract_wallet)
            @contract_wallet
          else
            @contract_wallet = find_contract(params[:contract_external_id])&.wallets&.find_by(code: params[:code])
          end
        end

        # Read raw rather than permitted, so that a null or a value of another shape is refused by the service
        # instead of dropped.
        def top_up_params
          top_up = params.require(:wallet_transaction)
          raise ActionController::ParameterMissing, :wallet_transaction unless top_up.is_a?(ActionController::Parameters)

          PARAMS.select { top_up.key?(it) }.index_with { unfiltered(top_up[it]) }
        end

        def resource_name
          "contract_wallet"
        end
      end
    end
  end
end
