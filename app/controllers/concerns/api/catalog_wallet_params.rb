# frozen_string_literal: true

module Api
  module CatalogWalletParams
    UNFILTERED_PARAMS = %i[tax_codes applies_to metadata].freeze

    private

    def catalog_wallet_params(root)
      wallet = params.require(root)
      raise ActionController::ParameterMissing, root unless wallet.is_a?(ActionController::Parameters)

      permitted = wallet.permit(
        :code,
        :name,
        :invoice_display_name,
        :currency,
        :tax_application,
        :priority,
        :top_up_min_amount_cents,
        :top_up_max_amount_cents,
        tax_codes: [],
        applies_to: {},
        metadata: {}
      ).to_h

      # Strong params drop a null and a value of another shape. The services need both: a null
      # metadata clears it, and another shape is refused instead of ignored.
      UNFILTERED_PARAMS.each do |key|
        permitted[key] = unfiltered(wallet[key]) if wallet.key?(key) && !permitted.key?(key)
      end

      permitted
    end

    # Strong params would drop a credit allocation of the wrong shape and save the others. The list goes
    # through as sent, without unknown keys, so that the service refuses a malformed one.
    def nested_credit_allocations_params(root)
      allocations = params.require(root)[:credit_allocations]

      if allocations.is_a?(Array)
        {credit_allocations: allocations.map { nested_credit_allocation(it) }}
      else
        {credit_allocations: unfiltered(allocations)}
      end
    end

    def nested_credit_allocation(allocation)
      if allocation.is_a?(ActionController::Parameters)
        allocation.to_unsafe_h.slice(*Api::CatalogWalletCreditAllocationParams::FIELDS)
      else
        unfiltered(allocation)
      end
    end

    def unfiltered(value)
      case value
      when ActionController::Parameters then value.to_unsafe_h
      when Array then value.map { unfiltered(it) }
      else value
      end
    end
  end
end
