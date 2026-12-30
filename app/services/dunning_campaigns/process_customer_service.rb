# frozen_string_literal: true

module DunningCampaigns
  class ProcessCustomerService < BaseService
    Result = BaseResult

    def initialize(customer:)
      @customer = customer
      @billing_entity = customer.billing_entity
      @dunning_campaign = applicable_dunning_campaign

      super()
    end

    def call
      return result unless customer.organization.auto_dunning_enabled?
      return result if customer.organization.billing_paused?
      return result if customer.exclude_from_dunning_campaign?
      return result unless dunning_campaign
      return result unless days_between_attempts_satisfied?

      thresholds = applicable_dunning_campaign_thresholds

      return result if thresholds.empty?

      increment_per_currency_attempts(thresholds)

      thresholds.each do |threshold|
        overdue_billing_entities_for(threshold.currency).each do |entity|
          DunningCampaigns::ProcessAttemptJob.perform_later(
            customer:,
            dunning_campaign_threshold: threshold,
            billing_entity: entity
          )
        end
      end

      if all_dunned_currencies_max_attempts_reached?
        SendWebhookJob.perform_later(
          "dunning_campaign.finished",
          customer,
          dunning_campaign_code: dunning_campaign.code
        )
      end

      result
    end

    private

    attr_reader :customer, :dunning_campaign, :billing_entity

    def applicable_dunning_campaign
      customer.applied_dunning_campaign || billing_entity.applied_dunning_campaign
    end

    def applicable_dunning_campaign_thresholds
      attempts = customer.dunning_currency_attempts
      overdue_balances.filter_map do |currency, amount_cents|
        next if (attempts[currency] || 0) >= dunning_campaign.max_attempts

        dunning_campaign
          .thresholds
          .where(currency:)
          .find_by("amount_cents <= ?", amount_cents)
      end
    end

    # With multi_connection, invoices collected through the manual payment connection are not dunned
    # (see ProcessAttemptService), so they do not count toward the thresholds.
    def overdue_balances
      return customer.overdue_balances unless customer.organization.feature_flag_enabled?(:multi_connection)

      customer.invoices.non_self_billed.payment_overdue
        .includes(:organization, payment_connection: :payment_provider_customer)
        .reject { it.payment_provider_customer&.manual? }
        .group_by(&:currency)
        .transform_values { |invoices| invoices.sum(&:total_amount_cents) }
    end

    def overdue_billing_entities_for(currency)
      entity_ids = customer
        .invoices
        .non_self_billed
        .payment_overdue
        .where(currency: currency)
        .where(ready_for_payment_processing: true)
        .distinct
        .pluck(:billing_entity_id)
      customer.organization.billing_entities.where(id: entity_ids)
    end

    def increment_per_currency_attempts(thresholds)
      attempts = customer.dunning_currency_attempts.dup
      thresholds.each do |threshold|
        attempts[threshold.currency] = (attempts[threshold.currency] || 0) + 1
      end
      customer.dunning_currency_attempts = attempts
      customer.last_dunning_campaign_attempt_at = Time.zone.now
      customer.save!
    end

    def all_dunned_currencies_max_attempts_reached?
      attempts = customer.dunning_currency_attempts
      return false if attempts.blank?

      attempts.all? do |_currency, count|
        count >= dunning_campaign.max_attempts
      end
    end

    def days_between_attempts_satisfied?
      return true unless customer.last_dunning_campaign_attempt_at

      next_attempt_date = customer.last_dunning_campaign_attempt_at + dunning_campaign.days_between_attempts.days

      Time.zone.now > next_attempt_date
    end
  end
end
