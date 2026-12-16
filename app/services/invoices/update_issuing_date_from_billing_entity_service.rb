# frozen_string_literal: true

module Invoices
  class UpdateIssuingDateFromBillingEntityService < BaseService
    Result = BaseResult[:invoice]

    def initialize(invoice:, previous_issuing_date_settings:)
      @invoice = invoice
      @previous_issuing_date_settings = previous_issuing_date_settings
      super
    end

    def call
      result.invoice = invoice
      return result unless invoice.draft?

      customer_settings = invoice.customer
      recurring = invoice.recurring?
      previous = IssuingDateService.new(customer_settings:, billing_entity_settings: previous_issuing_date_settings, recurring:)
      current = IssuingDateService.new(customer_settings:, billing_entity_settings: invoice.billing_entity, recurring:)

      invoice.issuing_date += current.issuing_date_adjustment - previous.issuing_date_adjustment
      invoice.expected_finalization_date += current.grace_period - previous.grace_period
      invoice.applied_grace_period = current.grace_period
      invoice.payment_due_date = invoice.snapshotted_payment_term.due_date_for(invoice.issuing_date)
      invoice.save!

      result
    end

    private

    attr_reader :invoice, :previous_issuing_date_settings
  end
end
