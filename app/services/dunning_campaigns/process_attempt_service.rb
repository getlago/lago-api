# frozen_string_literal: true

module DunningCampaigns
  class ProcessAttemptService < BaseService
    Result = BaseResult[:customer, :payment_request, :payment_requests]

    def initialize(customer:, dunning_campaign_threshold:, billing_entity:)
      @customer = customer
      @dunning_campaign_threshold = dunning_campaign_threshold
      @dunning_campaign = dunning_campaign_threshold.dunning_campaign
      @organization = customer.organization
      @billing_entity = billing_entity

      super
    end

    def call
      return result unless organization.auto_dunning_enabled?
      return result if organization.billing_paused?
      return result unless applicable_dunning_campaign?
      return result unless dunning_campaign_threshold_reached?

      ActiveRecord::Base.transaction do
        result.payment_requests = invoice_id_groups.map do |invoice_ids|
          PaymentRequests::CreateService.call(
            organization:,
            params: {
              external_customer_id: customer.external_id,
              lago_invoice_ids: invoice_ids
            },
            dunning_campaign:
          ).raise_if_error!.payment_request
        end

        result.customer = customer
        result.payment_request = result.payment_requests.first
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    end

    private

    attr_reader :customer, :dunning_campaign, :dunning_campaign_threshold, :organization, :billing_entity

    def applicable_dunning_campaign?
      return false if customer.exclude_from_dunning_campaign?

      custom_campaign = customer.applied_dunning_campaign
      # Dunning campaign is resolved at the customer level (from their own billing entity), not from the invoice's BE.
      default_campaign = customer.billing_entity.applied_dunning_campaign

      custom_campaign == dunning_campaign || (!custom_campaign && default_campaign == dunning_campaign)
    end

    def dunning_campaign_threshold_reached?
      dunnable_amount_cents >= dunning_campaign_threshold.amount_cents
    end

    def dunnable_amount_cents
      return overdue_invoices_in_currency.sum(:total_amount_cents) unless multi_connection?

      dunnable_invoices_in_currency.sum(&:total_amount_cents)
    end

    def overdue_invoices_in_currency
      @overdue_invoices_in_currency ||= customer
        .invoices
        .non_self_billed
        .payment_overdue
        .where(ready_for_payment_processing: true)
        .where(currency: dunning_campaign_threshold.currency)
    end

    def overdue_invoices
      overdue_invoices_in_currency.where(billing_entity_id: billing_entity.id)
    end

    # With multi_connection, invoices collected through the manual payment connection are not dunned, so they
    # count neither toward the threshold nor in the payment requests.
    def dunnable_invoices_in_currency
      @dunnable_invoices_in_currency ||= overdue_invoices_in_currency
        .order(:issuing_date, :id)
        .includes(:organization, :customer, payment_connection: :payment_provider_customer, accounting_connection: :integration_customer)
        .reject { it.payment_provider_customer&.manual? }
    end

    # A payment request refuses invoices collected through different payment connections or syncing to different
    # accounting connections, so with multi_connection the overdue invoices get one request per pair of connections.
    def invoice_id_groups
      return [overdue_invoices.order(:issuing_date, :id).pluck(:id)] unless multi_connection?

      dunnable_invoices_in_currency
        .select { it.billing_entity_id == billing_entity.id }
        .group_by { [it.accounting_integration_customer, it.payment_provider_customer] }
        .values
        .map { |invoices| invoices.map(&:id) }
    end

    def multi_connection?
      organization.feature_flag_enabled?(:multi_connection)
    end
  end
end
