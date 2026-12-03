# frozen_string_literal: true

module Api
  module V2
    module ContractWallets
      class CreditAllocationsController < Api::V2::BaseController
        include Api::RequiresCatalogWallets
        include Api::V2::ContractLookup
        include Api::CatalogWalletCreditAllocationParams

        serializable_with ::V2::CatalogWalletCreditAllocationSerializer

        before_action :reject_pagination!, only: :index
        before_action :ensure_contract_wallet
        before_action :find_credit_allocation, only: %i[show update destroy]

        def index
          render_credit_allocations(
            contract_wallet.credit_allocations
              .with_granted_billing_cycles
              .preload(::V2::CatalogWalletCreditAllocationSerializer::PRELOADS)
              .order(::CursorPagination::DEFAULT_SORT)
          )
        end

        def show
          render_credit_allocation(credit_allocation)
        end

        def create
          result = ::CatalogWalletCreditAllocations::CreateService.call(catalog_wallet: contract_wallet, params: input_params)

          if result.success?
            render_credit_allocation(result.credit_allocation)
          else
            render_error_response(result)
          end
        end

        def update
          result = ::CatalogWalletCreditAllocations::UpdateService.call(credit_allocation:, params: input_params)

          if result.success?
            render_credit_allocation(result.credit_allocation)
          else
            render_error_response(result)
          end
        end

        def destroy
          result = ::CatalogWalletCreditAllocations::DestroyService.call(credit_allocation:)

          if result.success?
            render_credit_allocation(result.credit_allocation)
          else
            render_error_response(result)
          end
        end

        private

        attr_reader :credit_allocation

        def ensure_contract_wallet
          not_found_error(resource: "contract_wallet") unless contract_wallet
        end

        def find_credit_allocation
          @credit_allocation = contract_wallet.credit_allocations.find_by(code: params[:code])

          not_found_error(resource: "credit_allocation") unless credit_allocation
        end

        def contract_wallet
          return @contract_wallet if defined?(@contract_wallet)

          @contract_wallet = find_contract(params[:contract_external_id])&.wallets&.find_by(code: params[:wallet_code])
        end

        def resource_name
          "contract_wallet"
        end
      end
    end
  end
end
