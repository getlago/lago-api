# frozen_string_literal: true

require "rails_helper"

RSpec.describe Contract::AppliedTax do
  subject(:applied_tax) { build(:contract_applied_tax) }

  it_behaves_like "paper_trail traceable"

  it { expect(described_class.table_name).to eq("contracts_taxes") }

  describe "associations" do
    it do
      expect(applied_tax).to belong_to(:contract)
      expect(applied_tax).to belong_to(:tax)
      expect(applied_tax).to belong_to(:organization)
    end
  end
end
