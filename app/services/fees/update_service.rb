# frozen_string_literal: true

module Fees
  class UpdateService < BaseService
    include BillingScheduleLock

    Result = BaseResult[:fee]

    def initialize(fee:, params:)
      @fee = fee
      @params = params

      super
    end

    def call
      return result.not_found_failure!(resource: "fee") if fee.nil?

      if params.key?(:payment_status)
        with_billing_schedule_lock { update_payment_status(params[:payment_status].to_s) }
      else
        fee.save!
      end

      result.fee = fee if result.success?
      result
    rescue BaseService::FailedResult => error
      result.fail_with_error!(error)
    end

    private

    attr_reader :fee, :params

    def update_payment_status(payment_status)
      return result.not_allowed_failure!(code: "invoiced_fee") if fee.invoice_id

      unless Fee.payment_statuses.key?(payment_status)
        return result.single_validation_failure!(
          field: :payment_status,
          error_code: "value_is_invalid",
          meta: {allowed_values: Fee.payment_statuses.keys}
        )
      end

      repeated_success = payment_status == "succeeded" && recorded_advance_payment?
      fee.payment_status = payment_status
      fee.succeeded_at = fee.payment_succeeded? ? Time.current : nil unless repeated_success
      fee.failed_at = fee.payment_failed? ? Time.current : nil
      fee.refunded_at = fee.payment_refunded? ? Time.current : nil
      fee.save!

      if fee.organization.product_catalog_enabled? && contract_advance? && fee.payment_succeeded? &&
          !repeated_success && fee.organization.feature_flag_enabled?(:late_payment_recovery)
        BillingOperations::ScheduleLatePaymentService.call!(fee:)
      end
    end

    def recorded_advance_payment?
      contract_advance? && fee.payment_succeeded? && fee.succeeded_at.present?
    end
  end
end
