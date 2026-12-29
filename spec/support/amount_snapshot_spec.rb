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

  describe ".rows of an invoice" do
    let(:first_invoice) { create(:invoice, total_amount_cents: 300) }
    let(:second_invoice) { create(:invoice, total_amount_cents: 50) }

    before do
      create(:fee, invoice: first_invoice, amount_cents: 200)
      create(:fee, invoice: first_invoice, amount_cents: 100)
      create(:fee, invoice: second_invoice, amount_cents: 50)
      create(:fee, invoice: second_invoice, amount_cents: 60, deleted_at: Time.current)
      create(:fee, invoice: nil, amount_cents: 70)
    end

    it "nests the sorted fees of each invoice, discarded ones included" do
      rows = described_class.rows(Invoice)

      expect(rows.map { |row| [row["total_amount_cents"], row["fees"].map { |fee| fee["amount_cents"] }] })
        .to contain_exactly([300, [100, 200]], [50, [50, 60]])
    end

    it "keeps every fee in the fee table, with or without an invoice" do
      # Sorted as text: "100," comes before "50,".
      expect(described_class.rows(Fee).map { |row| row["amount_cents"] }).to eq([100, 200, 50, 60, 70])
    end
  end

  describe ".rows of a fee" do
    let(:invoice) { create(:invoice) }
    let(:metrics) { %w[seats storage].map { |code| create(:billable_metric, code:) } }
    let(:charge_fees) do
      metrics.zip([100, 900]).map do |billable_metric, amount_cents|
        create(:charge_fee, invoice:, charge: create(:standard_charge, billable_metric:), amount_cents:)
      end
    end

    it "tells a discarded fee from a kept one" do
      fee = create(:fee, invoice:)
      kept = described_class.rows(Fee).sole
      fee.discard!

      expect(kept).to include("discarded" => false, "item_code" => nil)
      expect(described_class.rows(Fee).sole).to eq(kept.merge("discarded" => true))
      expect(described_class.rows(Invoice).sole["fees"].sole).to include("discarded" => true)
    end

    it "tells apart two charge fees that swap their amounts" do
      charge_fees
      rows = described_class.rows(Invoice)
      charge_fees.first.update!(amount_cents: 900)
      charge_fees.last.update!(amount_cents: 100)

      expect(rows.sole["fees"].map { |fee| fee.values_at("item_code", "amount_cents") }).to eq([["seats", 100], ["storage", 900]])
      expect(described_class.rows(Invoice)).not_to eq(rows)
    end

    it "names a fixed charge fee by its add-on" do
      create(:fixed_charge_fee, invoice:, fixed_charge: create(:fixed_charge, add_on: create(:add_on, code: "setup")))

      expect(described_class.rows(Fee).sole).to include("item_code" => "setup")
    end

    it "names a one-off fee by its add-on" do
      create(:one_off_fee, invoice:, add_on: create(:add_on, code: "training"))

      expect(described_class.rows(Fee).sole).to include("item_code" => "training")
    end

    it "names the group and the charge filter values, discarded or not" do
      billable_metric = create(:billable_metric)
      charge_filter = create(:charge_filter, charge: create(:standard_charge, billable_metric:))
      billable_metric_filter = create(:billable_metric_filter, billable_metric:, key: "region", values: %w[eu us])
      filter_value = create(:charge_filter_value, charge_filter:, billable_metric_filter:, values: ["eu"])
      create(:charge_fee, invoice:, charge: charge_filter.charge, charge_filter:, grouped_by: {"team" => "a"})
      expected = {"grouped_by" => {"team" => "a"}, "charge_filter" => [["region", ["eu"]]]}

      expect(described_class.rows(Fee).sole).to include(expected)
      filter_value.discard!
      charge_filter.discard!
      expect(described_class.rows(Fee).sole).to include(expected)
    end
  end

  describe ".rows of a parent" do
    let(:fee) { create(:fee, invoice: create(:invoice)) }
    let(:wallet) { create(:wallet) }

    it "nests the rows of its children" do
      create(:credit, invoice: fee.invoice, amount_cents: 11)
      create(:invoice_applied_tax, invoice: fee.invoice, amount_cents: 12)
      create(:applied_usage_threshold, invoice: fee.invoice, usage_threshold: create(:usage_threshold, amount_cents: 13))
      create(:fee_applied_tax, fee:, amount_cents: 14)
      create(:pricing_unit_usage, fee:, amount_cents: 15)
      row = described_class.rows(Invoice).find { |invoice| invoice["fees"].any? }

      expect(row["credits"].sole).to include("amount_cents" => 11)
      expect(row["applied_taxes"].sole).to include("amount_cents" => 12)
      expect(row["applied_usage_thresholds"].sole).to include("threshold_amount_cents" => 13)
      expect(row["fees"].sole["applied_taxes"].sole).to include("amount_cents" => 14)
      expect(row["fees"].sole["pricing_unit_usages"].sole).to include("amount_cents" => 15)
    end

    it "nests the items and taxes of a credit note under it" do
      credit_note = create(:credit_note, invoice: fee.invoice)
      create(:credit_note_item, credit_note:, fee:, amount_cents: 16)
      create(:credit_note_applied_tax, credit_note:, amount_cents: 17)
      row = described_class.rows(CreditNote).sole

      expect(row["items"].sole).to include("amount_cents" => 16)
      expect(row["applied_taxes"].sole).to include("amount_cents" => 17)
    end

    it "nests wallet transactions and their consumptions under each wallet" do
      inbound = create(:wallet_transaction, wallet:, transaction_type: :inbound, remaining_amount_cents: 100)
      outbound = create(:wallet_transaction, wallet:, transaction_type: :outbound)
      create(
        :wallet_transaction_consumption,
        wallet:, inbound_wallet_transaction: inbound, outbound_wallet_transaction: outbound, consumed_amount_cents: 7
      )
      rows = described_class.rows(Wallet).sole["wallet_transactions"].index_by { |row| row["transaction_type"] }

      expect(rows["inbound"]["consumptions"].sole).to eq("consumed_amount_cents" => 7)
      expect(rows["inbound"]["fundings"]).to be_empty
      expect(rows["outbound"]["fundings"].sole).to eq("consumed_amount_cents" => 7)
    end
  end

  describe ".rows of an applied coupon" do
    let(:applied_coupon) { create(:applied_coupon, amount_cents: 200) }

    before do
      create(:credit, applied_coupon:, invoice: create(:invoice), amount_cents: 30)
      create(:credit, applied_coupon:, invoice: create(:invoice, :voided), amount_cents: 50)
      create(:applied_coupon, amount_cents: 500, frequency: "forever")
      create(
        :applied_coupon,
        coupon: create(:coupon, coupon_type: "percentage", percentage_rate: 10, amount_cents: nil, amount_currency: nil),
        amount_cents: 40, percentage_rate: 10
      )
      create(:applied_coupon, amount_cents: nil)
    end

    it "returns the remaining amount of a one-time fixed amount only" do
      rows = described_class.rows(AppliedCoupon)

      # 200 - 30: the credit of a voided invoice is given back.
      expect(rows.map { |row| row.values_at("amount_cents", "percentage_rate", "remaining_amount_cents") })
        .to contain_exactly([200, nil, 170], [500, nil, nil], [40, "10.0", nil], [nil, nil, nil])
    end
  end

  describe ".invoice_numbers" do
    context "with numbers of several billing entities" do
      before do
        %w[HOO-1F2C-202405-002 O'K-00AB-001-003 BENT-1-001-001 ZED-9D9D-001-003 DE-00AB-001-001].each do |number|
          create(:invoice, number:)
        end
        create(:invoice, :draft, number: "HOO-1F2C-DRAFT")
      end

      it "returns the sorted numbers without the generated prefixes" do
        expect(described_class.invoice_numbers).to eq(%w[001-001 001-003 001-003 202405-002 BENT-1-001-001 DRAFT])
      end
    end

    context "with a number generated by the application" do
      before { create(:invoice) }

      it "removes the prefix" do
        expect(described_class.invoice_numbers).to eq(["DRAFT"])
      end
    end
  end

  describe ".line" do
    before { create(:invoice, number: "HOO-1F2C-001-001") }

    it "returns the example and the rows of each table as JSON" do |example|
      line = JSON.parse(described_class.line(example))

      expect(line.keys).to eq(%w[example file invoice_numbers records])
      expect(line["invoice_numbers"]).to eq(["001-001"])
      expect(line["records"].keys).to eq(described_class::MODELS)
    end

    context "with a wallet and an applied coupon" do
      before do
        create(:wallet, balance_cents: 1250, credits_balance: "12.5", ongoing_balance_cents: 900)
        create(:applied_coupon, amount_cents: 200)
      end

      it "holds their balances" do |example|
        records = JSON.parse(described_class.line(example))["records"]

        expect(records["Wallet"].sole).to include(
          "balance_cents" => 1250, "balance_currency" => "EUR", "credits_balance" => "12.5",
          "ongoing_balance_cents" => 900, "status" => "active"
        )
        expect(records["AppliedCoupon"].sole).to include("amount_cents" => 200, "remaining_amount_cents" => 200)
      end
    end
  end
end
