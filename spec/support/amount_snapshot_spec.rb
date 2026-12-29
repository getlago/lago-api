# frozen_string_literal: true

require "rails_helper"

RSpec.describe AmountSnapshot do
  describe ".columns" do
    it "returns the sorted amount and label columns without ids" do
      columns = described_class.columns(Invoice)

      expect(columns).to include("total_amount_cents", "currency", "status")
      expect(columns.grep(/_id\z/)).to be_empty
      expect(columns).to eq(columns.sort)
      expect(described_class.columns(Fee::AppliedTax)).to include("tax_rate")
      expect(described_class.columns(Fee::AppliedTax)).not_to include("tax_code")
    end

    it "returns the currency columns whatever their name" do
      expect(described_class.columns(Invoice)).to include("currency")
      expect(described_class.columns(Fee)).to include("amount_currency")
      expect(described_class.columns(CreditNote)).to include("total_amount_currency", "credit_amount_currency")
    end
  end

  describe ".scenario?" do
    def example_in(file_path)
      instance_double(RSpec::Core::Example, metadata: {file_path:})
    end

    it "is true for an example of a scenario file" do
      expect(described_class.scenario?(example_in("./spec/scenarios/invoices/preview_spec.rb"))).to be(true)
    end

    it "is false for an example of another spec file" do
      expect(described_class.scenario?(example_in("./spec/services/invoices/preview_service_spec.rb"))).to be(false)
    end
  end

  describe ".rows" do
    before do
      create(:fee, amount_cents: 200)
      create(:fee, amount_cents: 100)
    end

    it "returns the rows sorted by their JSON text with decimals as strings" do
      rows = described_class.rows(Fee)

      expect(rows.map { |row| row["amount_cents"] }).to eq([100, 200])
      expect(rows.map { |row| row["precise_amount_cents"] }).to all(be_a(String))
    end
  end

  describe ".line" do
    it "returns the example and the rows of each table as JSON" do |example|
      line = JSON.parse(described_class.line(example))

      expect(line.keys).to eq(%w[example file records])
      expect(line["records"].keys).to eq(described_class::MODELS)
    end
  end
end
