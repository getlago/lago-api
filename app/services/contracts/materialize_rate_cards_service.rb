# frozen_string_literal: true

module Contracts
  # Materializes the plan's rate cards onto the contract: one
  # contract_rate_card per plan_rate_card, carrying the billing lifecycle
  # (anchor, clock, units) and a copy of the entry's phase timeline. A
  # contracted plan is locked, so the copy never drifts from it, and the
  # contract owns its phases from day one: they can be authored on the card
  # without reaching back into the plan.
  class MaterializeRateCardsService < BaseService
    Result = BaseResult[:contract_rate_cards]

    def initialize(contract:)
      @contract = contract
      super
    end

    def call
      return result unless contract.catalog_plan

      materialized = []
      billing_timezone = contract.customer.applicable_timezone
      ActiveRecord::Base.transaction do
        # Locked so a concurrent phase edit (FOR UPDATE on the card) waits for
        # this contract to commit and then hits plan_locked, instead of landing a
        # phase the copy missed. FOR SHARE lets contracts on one plan run in parallel.
        contract.catalog_plan.applied_rate_cards.lock("FOR SHARE").includes(rate_phases: :rate_override).find_each do |plan_rate_card|
          card = contract.applied_rate_cards.create!(
            organization: contract.organization,
            rate_card: plan_rate_card.rate_card,
            billing_timezone:,
            **contract.default_rate_card_lifecycle(timezone: billing_timezone)
          )
          if plan_rate_card.units.present?
            card.terms.create!(organization: contract.organization, units: plan_rate_card.units, effective_date: card.effective_date)
          end
          copy_rate_phases(plan_rate_card, card)
          ContractRateCards::SeedLifecycleService.call!(contract_rate_card: card)
          materialized << card
        end
      end

      result.contract_rate_cards = materialized
      result
    end

    private

    attr_reader :contract

    def copy_rate_phases(plan_rate_card, card)
      plan_rate_card.rate_phases.each do |phase|
        card.rate_phases.create!(
          organization: contract.organization,
          code: phase.code,
          position: phase.position,
          name: phase.name,
          billing_interval_cycle_count: phase.billing_interval_cycle_count,
          rate_override: copy_rate_override(phase.rate_override, card)
        )
      end
    end

    # A phase owns its override (unique index), so the copy gets its own row.
    def copy_rate_override(rate_override, card)
      return if rate_override.nil?

      copy = rate_override.dup
      copy.billable_metric = card.rate_card.product.billable_metric
      copy.save!
      copy
    end
  end
end
