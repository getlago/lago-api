# frozen_string_literal: true

module Api
  module V2
    module PlanWallets
      class CreditAllocationsController < Api::V2::BaseController
        include Api::RequiresCatalogWallets
        include Api::CatalogWalletCreditAllocationParams

        serializable_with ::V2::CatalogWalletCreditAllocationSerializer

        before_action :reject_pagination!, only: :index
        before_action :ensure_plan_wallet
        before_action :find_credit_allocation, only: %i[show update destroy]

        def index
          render_credit_allocations(::V2::CatalogWalletCreditAllocationSerializer.listed(plan_wallet.credit_allocations))
        end

        def show
          render_credit_allocation(credit_allocation)
        end

        def create
          result = ::CatalogWalletCreditAllocations::CreateService.call(plan_wallet:, params: input_params)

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

        def ensure_plan_wallet
          not_found_error(resource: "plan_wallet") unless plan_wallet
        end

        def find_credit_allocation
          @credit_allocation = plan_wallet.credit_allocations.find_by(code: params[:code])

          not_found_error(resource: "credit_allocation") unless credit_allocation
        end

        def plan_wallet
          return @plan_wallet if defined?(@plan_wallet)

          catalog_plan = current_organization.catalog_plans.find_by(code: params[:plan_code])
          @plan_wallet = catalog_plan&.wallets&.find_by(code: params[:wallet_code])
        end

        def resource_name
          "plan_wallet"
        end
      end
    end
  end
end
