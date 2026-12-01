# frozen_string_literal: true

module Billing
  module RateCards
    class BuildScheduleService < BaseService
      Result = BaseResult[:schedule]

      def initialize(contract_rate_card:)
        @contract_rate_card = contract_rate_card
        super
      end

      def call
        rate_card = contract_rate_card.rate_card
        rates = rate_card.rates.to_a

        if rates.empty?
          result.not_found_failure!(resource: "rate")
        else
          contract = contract_rate_card.contract
          terms = Terms.new(
            timing: rate_card.billing_timing, prorated: rate_card.proration?,
            billing_scope: contract_rate_card.billing_scope,
            regroups_paid_fees: contract_rate_card.regroups_paid_fees?
          )

          result.schedule = Schedule.new(
            rates:,
            billable_metric: rate_card.product.metered? ? rate_card.product.billable_metric : nil,
            terms:,
            phases:,
            starts_at: contract_rate_card.effective_date_in_customer_timezone,
            ends_at: contract.billing_ends_at,
            termination_billing_at: contract.terminated_at,
            anchor_date: contract_rate_card.billing_anchor_date,
            timezone:
          )
        end

        result
      rescue ArgumentError => error
        result.service_failure!(code: "invalid_billing_schedule", message: error.message)
      end

      private

      attr_reader :contract_rate_card

      def timezone
        contract_rate_card.contract.customer.applicable_timezone
      end

      def phases
        configured = contract_rate_card.rate_phases.map do |rate_phase|
          Phase.new(
            code: rate_phase.code,
            billing_interval_cycle_count: rate_phase.billing_interval_cycle_count,
            rate_override: rate_phase.rate_override
          )
        end

        if configured.last&.unbounded?
          configured
        else
          configured + [Phase.default]
        end
      end
    end
  end
end
