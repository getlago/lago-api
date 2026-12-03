# frozen_string_literal: true

module Billing
  class Context
    delegate :external_id,
      :applicable_billing_entity_id,
      :organization,
      :organization_id,
      :customer,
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

    # End of the latest charges period a periodic or terminating invoice billed before the time given.
    # Loaded once per context, as every filter and group of a charge aggregates with the same one.
    def last_billed_charges_to_datetime(before:)
      return unless subscription?

      @last_billed_charges_to_datetime ||= {}
      return @last_billed_charges_to_datetime[before] if @last_billed_charges_to_datetime.key?(before)

      @last_billed_charges_to_datetime[before] = record.invoice_subscriptions
        .where(invoicing_reason: %i[subscription_periodic subscription_terminating])
        .where(charges_to_datetime: ...before)
        .maximum(:charges_to_datetime)
    end

    private

    attr_reader :record

    def raise_contract_context_not_supported(method_name)
      raise NotImplementedError, "contract-backed billing contexts do not have #{method_name} yet"
    end
  end
end
