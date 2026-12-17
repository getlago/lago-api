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

      invoice.with_lock do
        next unless invoice.draft?

        customer_settings = invoice.customer
        recurring = invoice.recurring?
        previous = IssuingDateService.new(customer_settings:, billing_entity_settings: previous_issuing_date_settings, recurring:)
        current = IssuingDateService.new(customer_settings:, billing_entity_settings: invoice.billing_entity, recurring:)

        current.apply_to_draft(invoice, previous:)
        invoice.applied_grace_period = current.grace_period
        invoice.save!
      end

      result
    end

    private

    attr_reader :invoice, :previous_issuing_date_settings
  end
end
