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

  describe "Scopes" do
    describe ".listed" do
      subject(:listed) { described_class.listed }

      let(:contract) { create(:contract) }
      let(:created_at) { Time.zone.parse("2026-09-28T10:00:00.000001Z") }
      let(:older) { create(:contract_applied_tax, contract:, created_at: created_at - 1.second) }
      let(:tied) { create_list(:contract_applied_tax, 2, contract:, created_at:) }

      before do
        older
        tied
        # A discarded tax whose link was kept.
        create(:contract_applied_tax, contract:, created_at:).tax.discard!
      end

      it "leaves out the links of discarded taxes" do
        expect(listed).to match_array([older, *tied])
      end

      it "ends with the keyset order" do
        expect(listed.to_sql).to end_with(%(ORDER BY "contracts_taxes"."created_at" DESC, "contracts_taxes"."id" DESC))
      end

      it "orders ties by id" do
        expect(listed.map(&:id)).to eq([*tied.map(&:id).sort.reverse, older.id])
      end

      it "selects the links only" do
        selected = listed.to_sql[/\ASELECT (.+?) FROM "contracts_taxes" INNER JOIN "taxes"/, 1]

        expect(selected.split(", ")).to all(start_with(%("contracts_taxes".)))
      end
    end
  end
end
