# frozen_string_literal: true

module Fees
  module BillingScheduleLock
    private

    def contract_advance?
      fee.product? && fee.pay_in_advance? && fee.contract_id.present?
    end

    def with_billing_schedule_lock
      return yield unless contract_advance?

      Customers::LockService.call!(customer_id: fee.contract.customer_id, scope: :billing_schedule) do
        # Roll back the payment with its recovery even inside a caller's transaction.
        ApplicationRecord.transaction(requires_new: true) do
          next result.not_found_failure!(resource: "fee") if fee.reload.discarded?

          yield
        end
      end
    rescue BaseLockService::FailedToAcquireLock => error
      result.lock_acquisition_failure!(message: error.message, error:)
    end
  end
end
