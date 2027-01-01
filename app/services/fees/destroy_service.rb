# frozen_string_literal: true

module Fees
  class DestroyService < BaseService
    include BillingScheduleLock

    Result = BaseResult[:fee]

    def initialize(fee:)
      @fee = fee

      super
    end

    def call
      return result.not_found_failure!(resource: "fee") unless fee

      with_billing_schedule_lock do
        next result.not_allowed_failure!(code: "invoiced_fee") if fee.invoice_id

        fee.discard!
        result.fee = fee
      end
      result
    end

    private

    attr_reader :fee
  end
end
