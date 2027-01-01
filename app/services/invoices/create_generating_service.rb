# frozen_string_literal: true

module Invoices
  class CreateGeneratingService < BaseService
    Result = BaseResult[:invoice]

    def initialize(customer:, invoice_type:, datetime:, currency:, charge_in_advance: false, skip_charges: false, invoice_id: nil, recurring: false, subscription_gated: false, billing_entity: nil, purchase_order_number: nil, payment_term: nil, payment_term_source: nil, subscription: nil, progressive_billing_trigger: nil, connections: nil) # rubocop:disable Metrics/ParameterLists
      @customer = customer
      @invoice_type = invoice_type
      @currency = currency
      @datetime = datetime
      @charge_in_advance = charge_in_advance
      @skip_charges = skip_charges
      @invoice_id = invoice_id
      @recurring = recurring
      @subscription_gated = subscription_gated
      @billing_entity = billing_entity
      @purchase_order_number = purchase_order_number
      @payment_term = payment_term
      @payment_term_source = payment_term_source
      @subscription = subscription
      @progressive_billing_trigger = progressive_billing_trigger
      @connections = connections

      super
    end

    def call
      return result.forbidden_failure! if customer.partner_account? && !organization.revenue_share_enabled?

      # requires_new so a failure in the block (e.g. duplicated_invoices) rolls this
      # invoice back even when the caller already holds an open lock transaction.
      ActiveRecord::Base.transaction(requires_new: true) do
        invoice = Invoice.create!(
          id: invoice_id || SecureRandom.uuid,
          organization:,
          billing_entity: invoice_billing_entity,
          customer:,
          invoice_type:,
          currency:,
          timezone: customer.applicable_timezone,
          status: :generating,
          issuing_date:,
          expected_finalization_date:,
          payment_due_date:,
          payment_term: payment_term.to_h,
          payment_term_source:,
          net_payment_term: payment_term.net_payment_term_alias,
          skip_charges:,
          self_billed: customer.partner_account?,
          purchase_order_number:,
          progressive_billing_trigger:
        )
        result.invoice = invoice

        Invoices::RefreshSearchTermsService.call!(invoice:)

        yield invoice if block_given?

        Invoices::SnapshotConnectionsService.call!(invoice:, connections:)
      end

      result
    end

    private

    attr_accessor :customer, :invoice_type, :currency, :datetime, :charge_in_advance, :skip_charges, :invoice_id, :recurring
    attr_accessor :subscription_gated, :billing_entity, :purchase_order_number, :subscription, :progressive_billing_trigger
    attr_reader :connections

    delegate :organization, to: :customer

    # Callers may pass an already-resolved term with its source.
    # Otherwise use ResolveService.
    def payment_term
      @payment_term || resolved_payment_term.payment_term
    end

    def payment_term_source
      @payment_term ? @payment_term_source : resolved_payment_term.source
    end

    def resolved_payment_term
      @resolved_payment_term ||= PaymentTerms::ResolveService.call!(customer:, subscription:, billing_entity: invoice_billing_entity)
    end

    # NOTE: accounting date must be in customer timezone
    def issuing_date
      date = datetime.in_time_zone(customer.applicable_timezone).to_date
      return date if !grace_period? || charge_in_advance

      issuing_date_service = Invoices::IssuingDateService.new(
        customer_settings: customer,
        billing_entity_settings: invoice_billing_entity,
        recurring:
      )
      date + issuing_date_service.issuing_date_adjustment.days
    end

    def expected_finalization_date
      date = datetime.in_time_zone(customer.applicable_timezone).to_date
      return date if !grace_period? || charge_in_advance

      date + applicable_invoice_grace_period.days
    end

    def grace_period?
      return false if subscription_gated

      invoice_type.to_sym.in?(%i[subscription contract])
    end

    def invoice_billing_entity
      @invoice_billing_entity ||= billing_entity || customer.billing_entity
    end

    def applicable_invoice_grace_period
      customer.applicable_invoice_grace_period(billing_entity: invoice_billing_entity)
    end

    def payment_due_date
      payment_term.due_date_for(issuing_date)
    end
  end
end
