# frozen_string_literal: true

module Fees
  module BillingScheduleLock
    private

    def contract_advance?
      fee.product? && fee.pay_in_advance? && fee.contract_id.present?
    end

    def with_billing_schedule_lock
      return yield unless fee.invoice_id.nil? && contract_advance? &&
        fee.contract_rate_card&.rate_card&.regroup_paid_fees_invoice?

      # Roll back the payment with its recovery even inside a caller's transaction.
      ApplicationRecord.transaction(requires_new: true) do
        Customers::LockService.call!(customer_id: fee.contract.customer_id, scope: :billing_schedule) do
          reload_fee_for_billing
          next result.not_found_failure!(resource: "fee") if fee.discarded?

          yield
        end
      end
    rescue BaseLockService::FailedToAcquireLock => error
      result.lock_acquisition_failure!(message: error.message, error:)
    end

    def reload_fee_for_billing
      # Load the associations needed for validation and recovery with the fresh fee.
      Fee.with_discarded.where(organization_id: fee.organization_id)
        .eager_load(:contract, :contract_rate_card, :rate_card_rate).scoping(all_queries: true) { fee.reload }
    end
  end
end
