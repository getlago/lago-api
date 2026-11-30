# frozen_string_literal: true

require "rails_helper"

RSpec.describe LifetimeUsage do
  subject(:lifetime_usage) { create(:lifetime_usage) }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:plan) { create_default(:plan) }
  let_it_be(:customer) { create_default(:customer) }

  it { is_expected.to belong_to(:organization) }
  # The monetized amounts read the currency of the subscription plan, so a nil subscription cannot be validated.
  it { is_expected.to belong_to(:subscription).without_validating_presence }

  describe "monetized amounts" do
    subject(:lifetime_usage) do
      create(
        :lifetime_usage,
        subscription:,
        current_usage_amount_cents: 100,
        invoiced_usage_amount_cents: 200,
        historical_usage_amount_cents: 300
      )
    end

    let(:subscription) { create(:subscription, plan: create(:plan, amount_currency: "USD")) }

    it "returns each amount as money in the plan currency" do
      expect(lifetime_usage.current_usage_amount).to eq(Money.new(100, "USD"))
      expect(lifetime_usage.invoiced_usage_amount).to eq(Money.new(200, "USD"))
      expect(lifetime_usage.historical_usage_amount).to eq(Money.new(300, "USD"))
    end
  end

  describe "default scope" do
    let!(:deleted_lifetime_usage) { create(:lifetime_usage, :deleted) }

    it "only returns non-deleted lifetime-usage objects" do
      expect(described_class.all).to eq([lifetime_usage])
      expect(described_class.unscoped.discarded).to eq([deleted_lifetime_usage])
    end
  end

  describe "Validations" do
    it "requires that current_usage_amount_cents is postive" do
      lifetime_usage.current_usage_amount_cents = -1
      expect(lifetime_usage).not_to be_valid

      lifetime_usage.current_usage_amount_cents = 1
      expect(lifetime_usage).to be_valid
    end

    it "requires that invoiced_usage_amount_cents is postive" do
      lifetime_usage.invoiced_usage_amount_cents = -1
      expect(lifetime_usage).not_to be_valid

      lifetime_usage.invoiced_usage_amount_cents = 1
      expect(lifetime_usage).to be_valid
    end

    it "requires that historical_usage_amount_cents is positive" do
      lifetime_usage.historical_usage_amount_cents = -1
      expect(lifetime_usage).not_to be_valid

      lifetime_usage.historical_usage_amount_cents = 0
      expect(lifetime_usage).to be_valid

      lifetime_usage.historical_usage_amount_cents = 1
      expect(lifetime_usage).to be_valid
    end
  end

  describe "#total_amount_cents" do
    it "returns the sum of the historical, invoiced, and current usage" do
      lifetime_usage.historical_usage_amount_cents = 100
      lifetime_usage.invoiced_usage_amount_cents = 200
      lifetime_usage.current_usage_amount_cents = 300

      expect(lifetime_usage.total_amount_cents).to eq(600)
    end
  end
end
