# frozen_string_literal: true

module Api
  module CatalogWalletCreditAllocationParams
    FIELDS = %i[
      code trigger product_code product_filter_code credit_amount threshold_credits purchase_amount_cents
      invoice_requires_successful_payment billing_cycles priority
    ].freeze

    private

    # Strong params would drop a value of the wrong type and save what is left. The fields go through as sent,
    # without unknown ones, so that the services refuse any malformed value.
    def input_params
      credit_allocation_params = params.require(:credit_allocation)
      unless credit_allocation_params.is_a?(ActionController::Parameters)
        raise ActionController::ParameterMissing, :credit_allocation
      end

      credit_allocation_params.to_unsafe_h.slice(*FIELDS)
    end
  end
end
