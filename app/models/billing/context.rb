# frozen_string_literal: true

module Billing
  class Context
    delegate :external_id,
      :applicable_billing_entity_id,
      :organization,
      :organization_id,
      :customer,
      :connection_snapshot,
      :purchase_order_number,
      :started_at,
      :terminated_at,
      :terminated?,
      :active?,
      :terminated_at?,
      :calendar?,
      :anniversary?,
      :fees,
      to: :record

    def self.from(subscription: nil, contract: nil, timezone: nil)
      new(subscription:, contract:, timezone:)
    end

    def self.for_contract_rate_card(card)
      from(contract: card.contract, timezone: card.applicable_billing_timezone)
    end

    # A contract context can run on a calendar other than its customer's (a rate card's billing timezone).
    # Subscriptions always bill on their customer's timezone.
    def initialize(subscription: nil, contract: nil, timezone: nil)
      raise ArgumentError, "exactly one of subscription or contract is required" unless [subscription, contract].compact.one?
      raise ArgumentError, "a timezone can only be given for a contract" if subscription && timezone

      @record = subscription || contract
      @timezone = timezone
    end

    def timezone
      @timezone || customer.applicable_timezone
    end

    def date_diff_with_timezone(from_datetime, to_datetime)
      record.date_diff_with_timezone(from_datetime, to_datetime, timezone:)
    end

    def subscription_id
      return record.id if subscription?

      raise NotImplementedError, "contract-backed billing contexts do not have a subscription id"
    end

    def contract_id
      contract&.id
    end

    def currency
      return subscription.plan.amount_currency if subscription?

      contract.currency
    end

    def applicable_billing_entity
      return record.applicable_billing_entity if contract?

      record.billing_entity || record.customer.billing_entity
    end

    def plan_id
      return record.plan_id if subscription?

      nil
    end

    def subscription
      record if subscription?
    end

    def contract
      record if contract?
    end

    def subscription?
      return @is_subscription if defined?(@is_subscription)

      @is_subscription = record.is_a?(::Subscription)
    end

    def contract?
      return @is_contract if defined?(@is_contract)

      @is_contract = record.is_a?(::Contract)
    end

    def subscription_at
      return record.subscription_at if subscription?

      record.started_at
    end

    def invoice_subscriptions
      return record.invoice_subscriptions if subscription?

      raise_contract_context_not_supported(:invoice_subscriptions)
    end

    def previous_subscription
      return record.previous_subscription if subscription?

      raise_contract_context_not_supported(:previous_subscription)
    end

    def previous_subscription_id
      return record.previous_subscription_id if subscription?

      raise_contract_context_not_supported(:previous_subscription_id)
    end

    def previous_subscription_id?
      if subscription?
        previous_subscription_id.present?
      else
        true
      end
    end

    def next_subscription
      return record.next_subscription if subscription?

      raise_contract_context_not_supported(:next_subscription)
    end

    def upgraded?
      return record.upgraded? if subscription?

      raise_contract_context_not_supported(:upgraded?)
    end

    def downgraded?
      return record.downgraded? if subscription?

      raise_contract_context_not_supported(:downgraded?)
    end

    # End of the latest charges period billed before the time given: by a periodic or terminating invoice of a
    # subscription, or by a processed arrears close of a contract card, as a contract's cards bill on their own
    # dates. Loaded once per time and card, as every filter and group of a charge aggregates with the same one.
    def last_billed_charges_to_datetime(before:, contract_rate_card: nil)
      @last_billed_charges_to_datetime ||= {}
      cache_key = [before, contract_rate_card&.id]
      return @last_billed_charges_to_datetime[cache_key] if @last_billed_charges_to_datetime.key?(cache_key)

      @last_billed_charges_to_datetime[cache_key] = if subscription?
        last_billed_subscription_period_end(before:)
      elsif contract_rate_card
        last_closed_coverage_end(before:, contract_rate_card:)
      end
    end

    # Without multi_connection, the customer's tax link. It is read from the loaded links, as a previewed customer
    # holds them in memory only.
    def tax_integration_customer
      if !organization.feature_flag_enabled?(:multi_connection)
        customer.integration_customers.find(&:tax_kind?)
      elsif subscription?
        record.effective_tax_connection
      else
        customer.integration_connection(:tax)
      end
    end

    private

    attr_reader :record

    def last_billed_subscription_period_end(before:)
      record.invoice_subscriptions
        .where(invoicing_reason: %i[subscription_periodic subscription_terminating])
        .where(charges_to_datetime: ...before)
        .maximum(:charges_to_datetime)
    end

    # Coverage is half-open: its inclusive end is the charges_to_datetime of the period it billed
    def last_closed_coverage_end(before:, contract_rate_card:)
      coverage_ended_at = BillingOperation.completed
        .where(organization_id:, contract_rate_card_id: contract_rate_card.id, action_type: "close_metered_arrears")
        .where(coverage_ended_at: ..before)
        .maximum(:coverage_ended_at)

      coverage_ended_at && BillingSegment.inclusive_end(coverage_ended_at)
    end

    def raise_contract_context_not_supported(method_name)
      raise NotImplementedError, "contract-backed billing contexts do not have #{method_name} yet"
    end
  end
end
