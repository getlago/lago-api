# frozen_string_literal: true

module PaymentReceipts
  class CreateService < BaseService
    Result = BaseResult[:payment_receipt]

    def initialize(payment:)
      @payment = payment
      @organization = payment&.payable&.organization
      @billing_entity = payment&.payable&.billing_entity
      super
    end

    def call
      return result.not_found_failure!(resource: "payment") unless payment
      return result.forbidden_failure! unless organization.issue_receipts_enabled?
      return result if payment.payable.customer.partner_account?
      return result if payment.payable_payment_status.to_s != "succeeded"
      return result if purchase_awaits_finalization?

      if payment.payment_receipt
        result.payment_receipt = payment.payment_receipt
        return result
      end

      result.payment_receipt = PaymentReceipt.create!(payment:, organization:, billing_entity:)

      SendWebhookJob.perform_later("payment_receipt.created", result.payment_receipt)
      Utils::ActivityLog.produce(result.payment_receipt, "payment_receipt.created")
      GenerateDocumentsJob.perform_later(payment_receipt: result.payment_receipt, notify: should_deliver_email?)

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue ActiveRecord::RecordNotUnique
      result.payment_receipt = payment.reload.payment_receipt
      result
    end

    private

    attr_reader :payment, :organization, :billing_entity

    # Read under the invoice lock, which a finalization step in progress holds until it commits.
    def purchase_awaits_finalization?
      return false unless payment.payable.is_a?(Invoice) && payment.payable.credit_purchase?

      ActiveRecord::Base.transaction { payment.payable.reload(lock: true).receipt_awaits_finalization? }
    end

    def should_deliver_email?
      License.premium? && billing_entity.email_settings.include?("payment_receipt.created")
    end
  end
end
