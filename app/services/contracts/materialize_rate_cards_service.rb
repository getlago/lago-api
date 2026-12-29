# frozen_string_literal: true

module Contracts
  # Materializes the plan's rate cards onto the contract: one
  # contract_rate_card per plan_rate_card, carrying the billing lifecycle
  # (anchor, clock, units), billing scope and a copy of the entry's phase timeline.
  # A plan that contracts follow is locked, so their copy never drifts from it, and
  # every contract owns its phases from day one: they can be authored on the card
  # without reaching back into the plan.
  class MaterializeRateCardsService < BaseService
    Result = BaseResult[:contract_rate_cards]

    def initialize(contract:, reset_billing_clock: true)
      @contract = contract
      @reset_billing_clock = reset_billing_clock
      super
    end

    def call
      return result unless contract.catalog_plan

      materialized = []
      ActiveRecord::Base.transaction do
        # Locked so a concurrent phase edit (FOR UPDATE on the card) waits for
        # this contract to commit and then hits plan_locked when the contract follows
        # the plan, instead of landing a phase the copy missed. FOR SHARE lets
        # contracts on one plan run in parallel.
        plan_rate_cards = contract.catalog_plan.applied_rate_cards.lock("FOR SHARE")
          .preload(rate_card: {product: :billable_metric}, rate_phases: {rate_override: :organization})
        creation_attributes = nil
        plan_rate_cards.find_each do |plan_rate_card|
          creation_attributes ||= contract.rate_card_creation_attributes
          card = contract.applied_rate_cards.create!(
            organization: contract.organization,
            rate_card: plan_rate_card.rate_card,
            billing_scope: plan_rate_card.billing_scope,
            **creation_attributes
          )
          if plan_rate_card.units.present?
            card.terms.create!(organization: contract.organization, units: plan_rate_card.units, effective_date: card.effective_date)
          end
          copy_rate_phases(plan_rate_card, card)
          materialized << card
        end

        initialize_billing_clocks(materialized) if reset_billing_clock && materialized.any?
      end

      result.contract_rate_cards = materialized
      result
    end

    private

    attr_reader :contract, :reset_billing_clock

    def initialize_billing_clocks(cards)
      cards.each_slice(ContractRateCard::BILLING_CLOCK_BATCH_SIZE) do |batch|
        ActiveRecord::Associations::Preloader.new(
          records: batch,
          associations: ContractRateCard::BILLING_CLOCK_PRELOADS
        ).call
        batch.each do |card|
          ContractRateCards::ResetBillingClockService.call!(contract_rate_card: card)
          # The service returns these cards; do not retain every rate history on them.
          card.rate_card.rates.reset
        end
      end
    end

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
      copy.organization = rate_override.organization
      copy.billable_metric = card.rate_card.product.billable_metric
      copy.save!
      copy
    end
  end
end
