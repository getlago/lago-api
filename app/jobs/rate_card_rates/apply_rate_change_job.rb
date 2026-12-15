# frozen_string_literal: true

module RateCardRates
  class ApplyRateChangeJob < ApplicationJob
    queue_as :default
    unique :until_executing, on_conflict: :log

    def perform(rate_card_rate_id)
      # A deleted rate still names the card whose schedule changed.
      rate = RateCardRate.with_discarded.find_by(id: rate_card_rate_id)
      return unless rate
      return unless rate.rate_card.kept?

      contract_ids = rate.rate_card.contract_applied_rate_cards
        .where(organization_id: rate.organization_id).select(:contract_id)
      customer_ids = affected_contracts(rate.organization.contracts.where(id: contract_ids), rate).select(:customer_id)
      rate.organization.customers.where(id: customer_ids).find_each do |customer|
        BillingOperations::ApplyRateChangeJob.perform_later(customer.id, rate.id)
      end
    end

    private

    # A contract terminated after the rate change still owes the grants of the cycles that rate prices before its end.
    def affected_contracts(contracts, rate)
      if rate.organization.catalog_wallets_enabled?
        contracts.active.or(contracts.terminated.where(terminated_at: rate.updated_at..))
      else
        contracts.active
      end
    end
  end
end
