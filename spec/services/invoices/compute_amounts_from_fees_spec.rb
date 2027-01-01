# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::ComputeAmountsFromFees do
  subject(:compute_amounts) { described_class.new(invoice:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:invoice) { create(:invoice, organization:, customer:) }

  let(:tax1) { create(:tax, :applied_to_billing_entity, organization:, rate: 10) }
  let(:tax2) { create(:tax, :applied_to_billing_entity, organization:, rate: 20) }

  let(:fee1) { create(:fee, invoice:, amount_cents: 151) }
  let(:fee2) { create(:fee, invoice:, amount_cents: 379, precise_coupons_amount_cents: 100) }

  before do
    tax1
    tax2

    fee1
    fee2

    create(:credit, invoice:, amount_cents: 100)
  end

  context "with coupons and wallet coverage" do
    let(:invoice) { create(:invoice, organization:, customer:, prepaid_credit_before_tax_amount_cents: 151 + 100) }
    let(:fee1) do
      create(:fee, invoice:, amount_cents: 151, precise_amount_cents: "150.8", precise_wallet_coverage_before_tax_amount_cents: 151)
    end
    let(:fee2) do
      create(:fee, invoice:, amount_cents: 379, precise_amount_cents: 379, precise_coupons_amount_cents: 100,
        precise_wallet_coverage_before_tax_amount_cents: 100, precise_wallet_coverage_after_tax_amount_cents: 50)
    end

    it "taxes the uncovered subtotal and leaves the after-tax payment to the caller" do
      expect(compute_amounts.call).to be_success
      expect(fee1.reload).to have_attributes(taxes_amount_cents: 0, taxes_precise_amount_cents: 0)
      expect(fee2.reload).to have_attributes(
        sub_total_excluding_taxes_amount_cents: 379 - 100 - 100, # fee less coupon and before-tax wallet credit
        taxes_amount_cents: 54 # 179 * (10% + 20%) = 53.7, rounded
      )
      expect(invoice).to have_attributes(
        fees_amount_cents: 151 + 379,
        coupons_amount_cents: 100,
        sub_total_excluding_taxes_amount_cents: 530 - 100 - (151 + 100), # fees less coupon and both wallet payments
        taxes_amount_cents: 54,
        total_amount_cents: 179 + 54
      )
    end
  end

  context "with every credit that changes the totals" do
    let(:invoice) do
      create(:invoice, organization:, customer:,
        progressive_billing_credit_amount_cents: 30,
        prepaid_credit_before_tax_amount_cents: 7,
        credit_notes_amount_cents: 11)
    end
    let(:fee1) { create(:fee, invoice:, amount_cents: 151, precise_wallet_coverage_before_tax_amount_cents: 7) }
    let(:fee2) { create(:fee, invoice:, amount_cents: 379, precise_coupons_amount_cents: 100 + 30) }

    # fee1 keeps its own tax, so the tax rate of the invoice depends on the sub total set before the taxes.
    before { create(:fee_applied_tax, fee: fee1, tax: tax1) }

    it "subtracts the credits before tax from the sub total and the credit notes from the total" do
      compute_amounts.call

      expect(invoice).to have_attributes(
        fees_amount_cents: 530, # 151 + 379
        coupons_amount_cents: 100,
        sub_total_excluding_taxes_amount_cents: 393, # 530 - 30 - 100 - 7
        taxes_amount_cents: 89, # (151 - 7 + 379 - 130) * 10% + (379 - 130) * 20% = 89.1, rounded
        taxes_rate: 22.67176, # 10 + 20 * (379 - 130) / 393
        sub_total_including_taxes_amount_cents: 482, # 393 + 89
        total_amount_cents: 471 # 482 - 11
      )
    end
  end

  it "applied taxes to the fees" do
    compute_amounts.call

    expect(fee1.reload.applied_taxes.count).to eq(2)
    expect(fee1.taxes_rate).to eq(30)
    expect(fee1.taxes_amount_cents).to eq(45) # 151 * (10 + 20) / 100

    expect(fee2.reload.applied_taxes.count).to eq(2)
    expect(fee2.taxes_rate).to eq(30)
    expect(fee2.taxes_amount_cents).to eq(84) # (379 - 100) * (10 + 20) / 100
  end

  context "when the invoice contains a product fee" do
    let(:plan) { create(:plan, organization:) }
    let(:subscription) { create(:subscription, organization:, customer:, plan:) }
    let(:rate_card) { create(:rate_card, organization:) }
    let(:rate_card_rate) { create(:rate_card_rate, organization:, rate_card:) }
    let(:fee1) do
      create(
        :product_fee,
        invoice:,
        subscription:,
        rate_card_rate:,
        amount_cents: 151,
        precise_amount_cents: 151
      )
    end
    let(:fee2) do
      create(
        :product_fee,
        invoice:,
        subscription:,
        rate_card_rate:,
        amount_cents: 379,
        precise_amount_cents: 379,
        precise_coupons_amount_cents: 100
      )
    end

    before do
      create(:rate_card_applied_tax, rate_card:, tax: tax1, organization:)
    end

    it "applies the rate card taxes through the invoice calculation entry point" do
      compute_amounts.call

      expect(fee1.reload.applied_taxes.map(&:tax_code)).to contain_exactly(tax1.code)
      expect(fee1).to have_attributes(taxes_rate: 10, taxes_amount_cents: 15)
      expect(invoice.applied_taxes.sole).to have_attributes(
        tax: tax1,
        tax_code: tax1.code,
        tax_rate: 10,
        amount_cents: 43,
        fees_amount_cents: 430
      )
      expect(invoice).to have_attributes(
        taxes_rate: 10,
        taxes_amount_cents: 43,
        sub_total_including_taxes_amount_cents: 473,
        total_amount_cents: 473
      )
    end

    context "with different taxes that have the same rate" do
      let(:same_rate_tax) { create(:tax, organization:, rate: tax1.rate, code: "same-rate-tax") }

      before do
        create(:rate_card_applied_tax, rate_card:, tax: same_rate_tax, organization:)
      end

      it "keeps separate invoice tax groups" do
        compute_amounts.call

        expect(invoice.applied_taxes.order(:tax_code).pluck(:tax_code, :tax_rate, :amount_cents)).to eq(
          [
            [same_rate_tax.code, 10, 43],
            [tax1.code, 10, 43]
          ]
        )
      end
    end

    context "with a zero-rate tax" do
      let(:zero_rate_tax) { create(:tax, organization:, rate: 0, code: "zero-rate-tax") }

      before do
        create(:rate_card_applied_tax, rate_card:, tax: zero_rate_tax, organization:)
      end

      it "keeps the zero-rate tax on the invoice" do
        compute_amounts.call

        expect(invoice.applied_taxes.find_by!(tax: zero_rate_tax)).to have_attributes(
          tax_code: zero_rate_tax.code,
          tax_rate: 0,
          amount_cents: 0,
          fees_amount_cents: 430
        )
      end
    end

    context "when fee tax amounts require rounding" do
      let(:fee1) do
        create(
          :product_fee,
          invoice:,
          subscription:,
          rate_card_rate:,
          amount_cents: 55,
          precise_amount_cents: 55
        )
      end
      let(:fee2) do
        create(
          :product_fee,
          invoice:,
          subscription:,
          rate_card_rate:,
          amount_cents: 55,
          precise_amount_cents: 55
        )
      end

      before do
        invoice.credits.destroy_all
      end

      it "rounds the combined invoice tax amount" do
        compute_amounts.call

        expect(invoice.fees.sum(&:taxes_amount_cents)).to eq(12)
        expect(invoice.applied_taxes.sole.amount_cents).to eq(11)
        expect(invoice.taxes_amount_cents).to eq(11)
      end
    end
  end

  context "when the invoice contains a credit purchase fee" do
    subject(:compute_amounts) { described_class.new(invoice: purchase_invoice) }

    let(:purchase_invoice) { create(:invoice, :credit_purchase, :open, organization:, customer:) }
    let(:contract) { create(:contract, organization:, customer:) }
    let(:tax_application) { "tax_on_purchase" }
    let(:wallet) { create(:catalog_wallet, organization:, customer:, contract:, tax_application:) }
    let(:wallet_transaction) do
      create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: wallet, purchase_amount_cents: 8000)
    end
    let(:purchase_fee) do
      create(
        :credit_purchase_fee,
        invoice: purchase_invoice,
        wallet_transaction:,
        amount_cents: 8000,
        precise_amount_cents: 8000
      )
    end
    let(:wallet_tax) { create(:tax, organization:, rate: 20, code: "wallet-tax") }

    before do
      purchase_fee
      create(:catalog_wallet_applied_tax, organization:, catalog_wallet: wallet, tax: wallet_tax)
    end

    it "applies the wallet taxes through the invoice calculation entry point" do
      compute_amounts.call

      expect(purchase_fee.reload.applied_taxes.sole).to have_attributes(
        tax: wallet_tax,
        tax_code: wallet_tax.code,
        tax_rate: 20,
        amount_cents: 1600 # 8000 * 20 / 100
      )
      expect(purchase_fee).to have_attributes(taxes_rate: 20, taxes_amount_cents: 1600)
      expect(purchase_invoice.applied_taxes.sole).to have_attributes(
        tax: wallet_tax,
        tax_code: wallet_tax.code,
        tax_rate: 20,
        amount_cents: 1600, # 8000 * 20 / 100
        fees_amount_cents: 8000
      )
      expect(purchase_invoice).to have_attributes(
        fees_amount_cents: 8000,
        taxes_rate: 20,
        taxes_amount_cents: 1600,
        sub_total_including_taxes_amount_cents: 9600, # 8000 + 1600
        total_amount_cents: 9600
      )
    end

    context "when the wallet is taxed on consumption" do
      let(:tax_application) { "tax_on_consumption" }

      it "leaves the purchase untaxed" do
        compute_amounts.call

        expect(purchase_fee.reload.applied_taxes).to be_empty
        expect(purchase_fee).to have_attributes(taxes_rate: 0, taxes_amount_cents: 0)
        expect(purchase_invoice.applied_taxes).to be_empty
        expect(purchase_invoice).to have_attributes(
          fees_amount_cents: 8000,
          taxes_rate: 0,
          taxes_amount_cents: 0,
          sub_total_including_taxes_amount_cents: 8000,
          total_amount_cents: 8000
        )
      end
    end
  end

  it "sets fees_amount_cents from the list of fees" do
    expect { compute_amounts.call }.to change(invoice, :fees_amount_cents).from(0).to(530)
  end

  it "sets coupons_amount_cents from the list of fees" do
    expect { compute_amounts.call }.to change(invoice, :coupons_amount_cents).from(0).to(100)
  end

  it "sets sub_total_excluding_taxes_amount_cents from the list of fees" do
    expect { compute_amounts.call }.to change(invoice, :sub_total_excluding_taxes_amount_cents).from(0).to(430)
  end

  it "sets taxes_amount_cents from the list of fees" do
    expect { compute_amounts.call }.to change(invoice, :taxes_amount_cents).from(0).to(129)
  end

  it "sets sub_total_including_taxes_amount_cents" do
    expect { compute_amounts.call }.to change(invoice, :sub_total_including_taxes_amount_cents).from(0).to(559)
  end

  it "sets total_amount_cents" do
    expect { compute_amounts.call }.to change(invoice, :total_amount_cents).from(0).to(559)
  end

  context "when a fee already has its applied taxes" do
    let(:fee1) { create(:fee, invoice:, amount_cents: 151, taxes_amount_cents: 15, taxes_rate: 10) }

    before do
      create(:fee_applied_tax, fee: fee1, tax: tax1, amount_cents: 15)
      invoice.fees.each { allow(it).to receive(:save!).and_call_original }
    end

    it "saves only the fees whose taxes it applies" do
      compute_amounts.call

      fees = invoice.fees.index_by(&:id)
      expect(fees[fee1.id]).not_to have_received(:save!)
      expect(fees[fee2.id]).to have_received(:save!).once
      expect(fee1.reload).to have_attributes(taxes_rate: 10, taxes_amount_cents: 15)
      expect(fee2.reload).to have_attributes(taxes_rate: 30, taxes_amount_cents: 84) # (379 - 100) * (10 + 20) / 100
    end
  end

  context "when invoice is not persisted and has no persisted fees" do
    subject { described_class.new(invoice: draft_invoice) }

    let(:draft_invoice) { build(:invoice, organization:, customer:, fees: fees) }
    let(:fees) do
      [build(:fee, amount_cents: 100), build(:fee, amount_cents: 150)]
    end

    it "avoids persisting fees" do
      result = subject.call

      expect(result.invoice.fees.length).to eq(2)
      expect(result.invoice.fees.map(&:id)).to eq([nil, nil])
    end

    it "calculates taxes amounts" do
      result = subject.call

      expect(result.invoice.taxes_rate).to eq(30)
    end
  end

  context "when invoice is one_off" do
    let(:invoice) { create(:invoice, organization:, customer:, invoice_type: :one_off) }

    it "applies taxes to fees regardless of invoice status" do
      compute_amounts.call

      expect(fee1.reload.applied_taxes.count).to eq(2)
      expect(fee1.taxes_rate).to eq(30)
    end

    context "when invoice is pending (deferred tax resolution)" do
      let(:invoice) { create(:invoice, :pending, organization:, customer:, invoice_type: :one_off) }

      it "applies taxes to fees" do
        compute_amounts.call

        expect(fee1.reload.applied_taxes.count).to eq(2)
      end
    end

    context "when invoice is failed" do
      let(:invoice) { create(:invoice, :failed, organization:, customer:, invoice_type: :one_off) }

      it "applies taxes to fees" do
        compute_amounts.call

        expect(fee1.reload.applied_taxes.count).to eq(2)
      end
    end
  end

  context "when invoice is advance_charges" do
    let(:invoice) { create(:invoice, organization:, customer:, invoice_type: :advance_charges) }

    it "does not apply taxes to fees" do
      compute_amounts.call

      expect(fee1.reload.applied_taxes).to be_empty
    end
  end

  context "when invoice is advance_charges regenerated from a voided invoice" do
    let(:voided_invoice) { create(:invoice, :voided, organization:, customer:, invoice_type: :advance_charges) }
    let(:invoice) do
      create(:invoice, organization:, customer:, invoice_type: :advance_charges, voided_invoice_id: voided_invoice.id)
    end

    it "applies taxes to fees" do
      compute_amounts.call

      expect(fee1.reload.applied_taxes.count).to eq(2)
      expect(fee1.taxes_amount_cents).to eq(45) # 151 * (10 + 20) / 100
    end
  end

  context "when taxes are fetched from external provider" do
    let(:integration) { create(:anrok_integration, organization:) }
    let(:integration_customer) { create(:anrok_customer, integration:, customer:) }
    let(:fee2) { create(:fee, invoice: nil) }

    let(:fee_taxes) do
      build(:tax_result,
        item_id: fee1.id,
        item_code: "lago_default_b2b",
        tax_breakdown: [
          build(:tax_breakdown_item, name: "tax 1", type: "type1", rate: "0.50", tax_amount: 75.5),
          build(:tax_breakdown_item, name: "tax 2", type: "type2", rate: "0.30", tax_amount: 45.3)
        ])
    end

    before do
      integration_customer

      invoice.credits.destroy_all
    end

    it "creates fee and invoice applied taxes and calculate totals" do
      described_class.new(invoice:, provider_taxes: [fee_taxes]).call

      expect(fee1.reload.applied_taxes.count).to eq(2)
      expect(fee1.taxes_rate).to eq(80)
      expect(fee1.taxes_amount_cents).to eq(121)

      expect(invoice.fees_amount_cents).to eq(151)
      expect(invoice.sub_total_excluding_taxes_amount_cents).to eq(151)
      expect(invoice.taxes_amount_cents).to eq(121)
      expect(invoice.sub_total_including_taxes_amount_cents).to eq(272)
      expect(invoice.taxes_rate).to eq(80)
      expect(invoice.total_amount_cents).to eq(272)
    end

    context "with multiple invoice fees" do
      subject(:result) { described_class.call(invoice:, provider_taxes:) }

      let(:fee2) { create(:fee, invoice:, amount_cents: 200, precise_amount_cents: 200) }
      let(:provider_taxes) { [fee_taxes] }

      it "fails when a taxable fee is missing from the response" do
        expect { result }.to raise_error(BaseService::FailedResult) do |error|
          expect(error.result.error.code).to eq("fee_missing_from_tax_response")
        end
        expect(fee2.applied_taxes).to be_empty
      end

      context "when the unreported fee has no amount" do
        let(:fee2) do
          create(:fee, invoice:, amount_cents: 0, precise_amount_cents: 0,
            taxes_amount_cents: 0, taxes_precise_amount_cents: 0)
        end

        it "leaves the unreported fee untaxed" do
          expect(result).to be_success
          expect(fee2.reload.applied_taxes).to be_empty
          expect(fee2.taxes_amount_cents).to eq(0)
          expect(invoice.taxes_amount_cents).to eq(121)
        end
      end

      context "when the response reorders fees and includes extra entries" do
        let(:second_fee_tax) { fee_taxes.tax_breakdown.first.with(tax_amount: 100) }
        let(:extra_tax) { second_fee_tax.with(tax_amount: 10) }
        let(:provider_taxes) do
          [
            fee_taxes.with(item_id: SecureRandom.uuid, tax_breakdown: [extra_tax]),
            fee_taxes.with(item_id: fee2.id, tax_breakdown: [second_fee_tax]),
            fee_taxes,
            fee_taxes.with(tax_breakdown: [extra_tax])
          ]
        end

        it "applies only the first matching response to each fee" do
          expect(result).to be_success
          expect(fee1.reload.applied_taxes.order(:tax_name).pluck(:amount_cents)).to eq([76, 45])
          expect(fee2.reload.applied_taxes.sole.amount_cents).to eq(100)
          expect(invoice.taxes_amount_cents).to eq(76 + 45 + 100)
          expect(invoice.total_amount_cents).to eq(151 + 200 + 76 + 45 + 100)
        end

        it "reads provider item IDs at most once per response entry" do
          tax_result_class = Integrations::Aggregator::Taxes::TaxResult
          item_id_reads = 0
          trace = TracePoint.new(:call, :c_call) do |event|
            item_id_reads += 1 if event.defined_class == tax_result_class && event.method_id == :item_id
          end

          expect(trace.enable { result }).to be_success
          expect(item_id_reads).to be <= provider_taxes.size
        end
      end
    end

    context "with an unsaved invoice and fee" do
      let(:draft_fee) { build(:fee, amount_cents: 151, precise_amount_cents: 151) }
      let(:draft_invoice) { build(:invoice, organization:, customer:, fees: [draft_fee]) }
      let(:provider_taxes) { [fee_taxes.with(item_id: nil)] }

      it "matches a nil provider item ID without persisting the fee" do
        result = described_class.call(invoice: draft_invoice, provider_taxes:)

        expect(result).to be_success
        expect(draft_fee).to have_attributes(id: nil, taxes_amount_cents: 121)
        expect(draft_invoice.taxes_amount_cents).to eq(121)
      end
    end

    context "with allocated provider taxes" do
      subject(:compute_provider_amounts) { described_class.new(invoice:, provider_taxes:).call }

      let(:charge) { create(:standard_charge, organization:) }
      let(:fee_amounts) { [333, 333, 334] }
      let(:fee1) { charge_fees.first }
      let(:charge_fees) do
        fee_amounts.map { |amount| create(:charge_fee, invoice:, charge:, amount_cents: amount, precise_amount_cents: amount) }
      end
      let(:breakdown) { [["VAT", "0.10", 100]] }
      let(:provider_total) { 100 }
      let(:expected_fee_taxes) { [33, 33, 34] }
      let(:expected_jurisdictions) { {"VAT" => 100} }
      let(:group_taxes) do
        build(:tax_result, tax_amount_cents: provider_total, tax_breakdown: breakdown.map do |name, rate, amount|
          build(:tax_breakdown_item, name:, type: "tax", rate:, tax_amount: amount)
        end)
      end
      let(:provider_taxes) do
        Integrations::Aggregator::Taxes::Invoices::ChargeFeeGroup.new(fees: charge_fees).split_taxes(group_taxes)
      end

      shared_examples "reconciled provider taxes" do
        it "preserves fee, jurisdiction and invoice totals" do
          compute_provider_amounts

          fee_taxes = charge_fees.map { |fee| fee.reload.taxes_amount_cents }
          expect(fee_taxes).to eq(expected_fee_taxes)
          expect(charge_fees.map { |fee| fee.applied_taxes.sum(&:amount_cents) }).to eq(fee_taxes)
          expect(invoice.taxes_amount_cents).to eq(fee_taxes.sum)
          expect(invoice.applied_taxes.to_h { |tax| [tax.tax_name, tax.amount_cents] }).to eq(expected_jurisdictions)
          expect(charge_fees.flat_map(&:applied_taxes).group_by(&:tax_name)
            .transform_values { |taxes| taxes.sum(&:amount_cents) }).to eq(expected_jurisdictions)
        end
      end

      include_examples "reconciled provider taxes"

      context "with different jurisdiction rates" do
        let(:fee_amounts) { [268, 25] }
        let(:breakdown) { [["State", "0.06", 18], ["City", "0.02", 6]] }
        let(:provider_total) { 24 }
        let(:expected_fee_taxes) { [21, 3] }
        let(:expected_jurisdictions) { {"State" => 18, "City" => 6} }

        include_examples "reconciled provider taxes"
      end

      context "with three jurisdictions and two fees" do
        let(:fee_amounts) { [100, 100] }
        let(:breakdown) { %w[State County City].map { |name| [name, "0.025", 5] } }
        let(:provider_total) { 15 }
        let(:expected_fee_taxes) { [9, 6] }
        let(:expected_jurisdictions) { {"State" => 5, "County" => 5, "City" => 5} }

        include_examples "reconciled provider taxes"

        context "with fifty fees" do
          let(:fee_amounts) { Array.new(50, 100) }
          let(:breakdown) { %w[State County City].map { |name| [name, "0.025", 125] } }
          let(:provider_total) { 375 }
          let(:expected_fee_taxes) { Array.new(25, 9) + Array.new(25, 6) }
          let(:expected_jurisdictions) { {"State" => 125, "County" => 125, "City" => 125} }

          include_examples "reconciled provider taxes"

          it "retains fractional cents on every fee and jurisdiction" do
            compute_provider_amounts

            expect(charge_fees.map { |fee| fee.reload.taxes_precise_amount_cents }).to eq(Array.new(50, 7.5.to_d))
            expect(charge_fees.flat_map(&:applied_taxes).map(&:precise_amount_cents)).to eq(Array.new(150, 2.5.to_d))
            expect(charge_fees.map(&:taxes_base_rate)).to eq(Array.new(50, 1))
          end
        end
      end

      context "with ungrouped fees" do
        let(:charge_fees) do
          [create(:charge_fee, invoice:, charge:, amount_cents: 100, precise_amount_cents: 100),
            create(:add_on_fee, invoice:, amount_cents: 100, precise_amount_cents: 100)]
        end
        let(:breakdown) { %w[State County City].map { |name| [name, "0.025", 2.5] } }
        let(:provider_total) { 8 }
        let(:expected_fee_taxes) { [8, 8] }
        let(:expected_jurisdictions) { {"State" => 6, "County" => 6, "City" => 4} }
        let(:provider_taxes) { charge_fees.map { |fee| group_taxes.with(item_key: fee.item_key, item_id: fee.id) } }

        include_examples "reconciled provider taxes"
      end
    end

    context "when the invoice contains a product fee" do
      let(:plan) { create(:plan, organization:) }
      let(:subscription) { create(:subscription, organization:, customer:, plan:) }
      let(:rate_card) { create(:rate_card, organization:) }
      let(:rate_card_rate) { create(:rate_card_rate, organization:, rate_card:) }
      let(:fee1) do
        create(
          :product_fee,
          invoice:,
          subscription:,
          rate_card_rate:,
          amount_cents: 151,
          precise_amount_cents: 151
        )
      end

      it "preserves provider tax metadata on the invoice" do
        described_class.new(invoice:, provider_taxes: [fee_taxes]).call

        expect(invoice.applied_taxes.order(:tax_code).pluck(
          :tax_description,
          :tax_code,
          :tax_name,
          :tax_rate,
          :amount_cents,
          :taxable_base_amount_cents
        )).to eq(
          [
            ["type1", "tax_1", "tax 1", 50, 76, 151],
            ["type2", "tax_2", "tax 2", 30, 45, 151]
          ]
        )
        expect(invoice).to have_attributes(taxes_amount_cents: 121, taxes_rate: 80)
      end
    end

    context "when provider taxes are not provided" do
      subject(:compute_amounts) { described_class.new(invoice:, provider_taxes: nil) }

      before do
        allow(invoice).to receive(:should_apply_provider_tax?).and_return(true)
        allow(Invoices::ApplyProviderTaxesService).to receive(:call!)
        allow(Invoices::ApplyTaxesService).to receive(:call!).and_call_original
      end

      it "applies regular taxes without fetching provider taxes" do
        compute_amounts.call

        expect(Invoices::ApplyProviderTaxesService).not_to have_received(:call!)
        expect(Invoices::ApplyTaxesService).to have_received(:call!).with(invoice:)
      end
    end
  end
end
