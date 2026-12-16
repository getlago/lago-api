# frozen_string_literal: true

module Customers
  class UpdateInvoiceIssuingDateSettingsService < BaseService
    Result = BaseResult[:customer]

    def initialize(customer:, params:)
      @customer = customer
      @params = params
      @previous_issuing_date_settings = {
        invoice_grace_period: customer.invoice_grace_period,
        subscription_invoice_issuing_date_anchor: customer.subscription_invoice_issuing_date_anchor,
        subscription_invoice_issuing_date_adjustment: customer.subscription_invoice_issuing_date_adjustment
      }
      super
    end

    def call
      set_issuing_date_settings

      ActiveRecord::Base.transaction do
        if customer.changed? && customer.save!
          customer.invoices.draft.preload(:billing_entity).find_in_batches do |drafts|
            contracts, subscriptions = drafts.partition(&:contract?)
            ActiveRecord::Associations::Preloader.new(records: contracts, associations: :billing_operations).call
            ActiveRecord::Associations::Preloader.new(records: subscriptions, associations: :invoice_subscriptions).call
            drafts.each { |invoice| update_draft_dates(invoice) }
          end

          customer.invoices.ready_to_be_finalized.find_each do |invoice|
            Invoices::FinalizeJob.perform_after_commit(invoice)
          end
        end
      end

      result.customer = customer
      result
    end

    private

    attr_reader :customer, :params, :previous_issuing_date_settings

    def set_issuing_date_settings
      billing_configuration = params[:billing_configuration]&.to_h || {}

      if billing_configuration.key?(:subscription_invoice_issuing_date_anchor)
        customer.subscription_invoice_issuing_date_anchor = billing_configuration[:subscription_invoice_issuing_date_anchor]
      end

      if billing_configuration.key?(:subscription_invoice_issuing_date_adjustment)
        customer.subscription_invoice_issuing_date_adjustment = billing_configuration[:subscription_invoice_issuing_date_adjustment]
      end

      if License.premium? && params.key?(:invoice_grace_period)
        customer.invoice_grace_period = params[:invoice_grace_period]
      end

      if License.premium? && billing_configuration.key?(:invoice_grace_period)
        customer.invoice_grace_period = billing_configuration[:invoice_grace_period]
      end
    end

    def update_draft_dates(invoice)
      invoice.customer = customer
      billing_entity_settings = invoice.issuing_date_billing_entity
      recurring = invoice.recurring?
      previous = Invoices::IssuingDateService.new(customer_settings: previous_issuing_date_settings, billing_entity_settings:, recurring:)
      current = Invoices::IssuingDateService.new(customer_settings: customer, billing_entity_settings:, recurring:)

      invoice.issuing_date += current.issuing_date_adjustment - previous.issuing_date_adjustment
      invoice.expected_finalization_date += current.grace_period - previous.grace_period
      invoice.payment_due_date = invoice.snapshotted_payment_term.due_date_for(invoice.issuing_date)
      invoice.save!
    end
  end
end
