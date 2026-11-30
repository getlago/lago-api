# frozen_string_literal: true

require "rails_helper"

RSpec.describe CreditNote::AppliedTax do
  subject(:applied_tax) { create(:credit_note_applied_tax) }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:customer) { create_default(:customer) }

  describe "associations" do
    it { is_expected.to belong_to(:credit_note) }
    it { is_expected.to belong_to(:tax).optional }
    it { is_expected.to belong_to(:organization) }
  end

  describe "monetization" do
    let(:applied_tax) do
      build(:credit_note_applied_tax, amount_cents: 200, amount_currency: "USD", base_amount_cents: 1000)
    end

    it "reads the amounts as Money in the amount currency" do
      expect(applied_tax.amount).to eq(Money.new(200, "USD"))
      expect(applied_tax.base_amount).to eq(Money.new(1000, "USD"))
    end
  end

  it_behaves_like "paper_trail traceable"
end
