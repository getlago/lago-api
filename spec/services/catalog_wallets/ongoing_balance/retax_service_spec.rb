# frozen_string_literal: true

require "rails_helper"

describe CatalogWallets::OngoingBalance::RetaxService do
  subject(:result) { described_class.call(contract:, fee_inputs:, coverage_by_fee:, timestamp:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:, currency: "EUR", timezone: "America/Los_Angeles") }
  let(:contract) { create(:contract, organization:, customer:) }
  let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:, rate_card: create(:rate_card, organization:)) }
  let(:rate_card_rate) { create(:rate_card_rate, organization:, rate_card: contract_rate_card.rate_card) }
  let(:timestamp) { Time.zone.parse("2027-02-10T03:00:00Z") }
  let(:invoice_total) { 120 }
  let(:invoice_taxes) { 20 }
  let(:invoice) do
    create(:invoice, :draft, organization:, customer:, currency: "EUR", issuing_date: Date.new(2027, 2, 1),
      total_amount_cents: invoice_total, taxes_amount_cents: invoice_taxes)
  end

  let(:fees) { {"Open" => make_fee(100, tax: 20)} }
  let(:coverage) { {"Open" => 40} }
  let(:fee_inputs) do
    fees.values.map do |fee|
      CatalogWallets::SpendingRules::FeeInput.new(
        fee:, window_started_at: Time.zone.parse("2027-02-01"), window_ended_at: Time.zone.parse("2027-03-01"), ranking_amount: BigDecimal("0")
      )
    end
  end
  let(:coverage_by_fee) { coverage.each_with_object({}.compare_by_identity) { |(label, cents), hash| hash[fees.fetch(label)] = cents } }

  def make_fee(amount, tax:, precise_tax: tax, draft_invoice: nil)
    attributes = {
      organization:,
      subscription: nil,
      contract:,
      contract_rate_card:,
      rate_card_rate:,
      billing_entity: customer.billing_entity,
      amount_cents: amount,
      precise_amount_cents: amount,
      amount_currency: "EUR",
      taxes_amount_cents: tax,
      taxes_precise_amount_cents: precise_tax
    }

    if draft_invoice
      create(:product_fee, invoice: draft_invoice, **attributes)
    else
      build(:product_fee, invoice: nil, **attributes)
    end
  end

  def tax_by_label
    labels = fees.each_with_object({}.compare_by_identity) { |(label, fee), hash| hash[fee] = label }
    result.tax_by_fee.to_h { |fee, tax| [labels.fetch(fee), tax] }
  end

  context "when the customer is taxed by Lago" do
    before do
      create(:customer_applied_tax, customer:, tax: create(:tax, organization:, rate: 20))
      allow(Fees::ApplyTaxesService).to receive(:call).and_call_original
      allow(Integrations::Aggregator::Taxes::Invoices::CreateDraftService).to receive(:call).and_call_original
    end

    context "with open-window fees" do
      let(:fees) do
        {
          "Partly covered" => make_fee(100, tax: 20),
          "Odd coverage" => make_fee(100, tax: 20),
          "Uncovered" => make_fee(100, tax: 20),
          "Not in coverage" => make_fee(100, tax: 20),
          "Fully covered" => make_fee(100, tax: 20),
          "Over covered" => make_fee(100, tax: 20)
        }
      end
      let(:coverage) do
        {"Partly covered" => 40, "Odd coverage" => 33, "Uncovered" => 0, "Fully covered" => 100, "Over covered" => 120}
      end

      it "prorates each covered fee's own tax on what is left, without a tax call" do
        expect(result).to be_success
        expect(tax_by_label).to eq(
          "Partly covered" => BigDecimal("12"), # 20 * (100 - 40) / 100.
          "Odd coverage" => BigDecimal("13.4"), # 20 * (100 - 33) / 100, unrounded.
          "Fully covered" => BigDecimal("0"),
          "Over covered" => BigDecimal("0") # Never a negative tax.
        )
        expect(result.invoice_caps).to eq({})
        expect(Fees::ApplyTaxesService).not_to have_received(:call)
        expect(Integrations::Aggregator::Taxes::Invoices::CreateDraftService).not_to have_received(:call)
      end
    end

    context "with an open-window fee whose precise tax differs from its rounded tax" do
      let(:fees) { {"Open" => make_fee(100, tax: 20, precise_tax: BigDecimal("19.6"))} }

      it "prorates the rounded tax, as the stage amount reads it" do
        expect(tax_by_label).to eq("Open" => BigDecimal("12")) # 20 * (100 - 40) / 100, never 19.6 * 60 / 100.
      end
    end

    context "with a draft invoice fee" do
      # The fee's own column disagrees with what the invoice booked: the booked split wins.
      let(:fees) { {"Draft" => make_fee(100, tax: 30, draft_invoice: invoice)} }
      let(:coverage) { {"Draft" => 40} }

      it "prorates the booked tax and caps the invoice at its total less the coverage and the tax no longer due" do
        expect(tax_by_label).to eq("Draft" => BigDecimal("12")) # booked 20 * (100 - 40) / 100.
        expect(result.invoice_caps).to eq(invoice => 72) # 120 - 40 - (20 - 12).
        expect(Fees::ApplyTaxesService).not_to have_received(:call)
      end

      it "saves nothing" do
        fee = fees.fetch("Draft")

        expect { result }.not_to change { [Fee.count, Fee::AppliedTax.count, Invoice.count] }
        expect(fee.reload).to have_attributes(amount_cents: 100, taxes_amount_cents: 30, taxes_precise_amount_cents: 30)
        expect(invoice.reload).to have_attributes(total_amount_cents: 120, taxes_amount_cents: 20)
      end

      context "when the tax left is fractional" do
        let(:coverage) { {"Draft" => 33} }

        it "rounds the cap to whole cents" do
          expect(tax_by_label).to eq("Draft" => BigDecimal("13.4")) # booked 20 * (100 - 33) / 100.
          expect(result.invoice_caps).to eq(invoice => 80) # 120 - 33 - (20 - 13.4) = 80.4, rounded.
        end
      end
    end

    context "with two fees on one draft invoice" do
      let(:invoice_total) { 240 }
      let(:invoice_taxes) { 40 }
      let(:fees) { {"First" => make_fee(100, tax: 20, draft_invoice: invoice), "Second" => make_fee(100, tax: 20, draft_invoice: invoice)} }

      context "with one fee covered" do
        let(:coverage) { {"First" => 40} }

        it "caps the invoice from the covered fee only" do
          expect(tax_by_label).to eq("First" => BigDecimal("12")) # 20 * (100 - 40) / 100.
          expect(result.invoice_caps).to eq(invoice => 240 - 40 - (20 - 12))
        end
      end

      context "with both fees covered" do
        let(:coverage) { {"First" => 40, "Second" => 30} }

        it "caps the invoice from both fees' coverage and tax no longer due" do
          expect(tax_by_label).to eq("First" => BigDecimal("12"), "Second" => BigDecimal("14")) # 20 * 60 / 100 and 20 * 70 / 100.
          expect(result.invoice_caps).to eq(invoice => 240 - (40 + 30) - ((20 - 12) + (20 - 14)))
        end
      end
    end
  end

  context "when the customer is linked to a tax provider" do
    let(:integration) { create(:anrok_integration, organization:) }
    let(:endpoint) { "https://api.nango.dev/action/trigger" }

    before do
      create(:anrok_customer, integration:, customer:)
      create(:netsuite_collection_mapping, integration:, mapping_type: :fallback_item,
        settings: {external_id: "1", external_account_code: "11", external_name: ""})
      allow(Integrations::Aggregator::Taxes::Invoices::CreateDraftService).to receive(:call).and_call_original

      # 20% of each row, capped at 10 per row.
      stub_request(:post, endpoint).to_return do |request|
        response = JSON.parse(File.read(Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/success_response.json")))
        provider_fee = response["succeededInvoices"].first["fees"].last
        response["succeededInvoices"].first["fees"] = JSON.parse(request.body)["input"].first["fees"].map do |item|
          tax = [item["amount_cents"] * 20 / 100, 10].min
          provider_fee.deep_dup.tap do |row|
            row["item_key"] = item["item_key"]
            row["amount_cents"] = item["amount_cents"]
            row["tax_amount_cents"] = tax
            row["tax_breakdown"].first["tax_amount"] = tax
          end
        end

        {body: response.to_json}
      end
    end

    context "with open-window fees" do
      let(:fees) do
        {
          "Partly covered" => make_fee(100, tax: 10),
          "Uncovered" => make_fee(100, tax: 10),
          "Fully covered" => make_fee(100, tax: 10)
        }
      end
      let(:coverage) { {"Partly covered" => 40, "Uncovered" => 0, "Fully covered" => 100} }

      it "re-taxes what is left on unsaved copies through one provider call reusing cached rates" do
        expect(result).to be_success
        expect(tax_by_label).to eq("Partly covered" => 10, "Fully covered" => 0) # min(20% of 60, 10); nothing left.
        expect(result.invoice_caps).to eq({})
        expect(Integrations::Aggregator::Taxes::Invoices::CreateDraftService).to have_received(:call).once do |invoice:, fees:, reuse_tax_rates:|
          expect(reuse_tax_rates).to be(true)
          expect(invoice).to have_attributes(issuing_date: Date.new(2027, 2, 9)) # 10 Feb 03:00 UTC is 9 Feb in Los Angeles.
          expect(fees.map(&:sub_total_excluding_taxes_amount_cents)).to eq([60])
        end
      end

      it "leaves the original fees untouched" do
        result

        expect(fees.values).to all(have_attributes(amount_cents: 100, precise_amount_cents: 100, taxes_amount_cents: 10, taxes_precise_amount_cents: 10))
        expect(fees.values.flat_map(&:applied_taxes)).to be_empty
      end

      context "when spying on the usage tax step" do
        before { allow(Contracts::ApplyUsageTaxesService).to receive(:call).and_call_original }

        it "lets the tax step turn transient provider errors into a failure" do
          result

          expect(Contracts::ApplyUsageTaxesService).to have_received(:call).with(hash_including(raise_transient_provider_errors: false))
        end

        context "when transient provider errors are raised to the caller" do
          subject(:result) { described_class.call(contract:, fee_inputs:, coverage_by_fee:, timestamp:, raise_transient_provider_errors: true) }

          it "passes the option to the tax step" do
            expect(result).to be_success
            expect(Contracts::ApplyUsageTaxesService).to have_received(:call).with(hash_including(raise_transient_provider_errors: true))
          end
        end
      end
    end

    context "with a draft invoice fee next to an open-window fee" do
      let(:fees) { {"Draft" => make_fee(100, tax: 20, draft_invoice: invoice), "Open" => make_fee(100, tax: 10)} }
      let(:coverage) { {"Draft" => 40, "Open" => 40} }

      it "re-taxes each group in its own call, the draft at its invoice's issuing date" do
        expect(tax_by_label).to eq("Draft" => 10, "Open" => 10)
        expect(result.invoice_caps).to eq(invoice => 70) # 120 - 40 - (20 - 10).
        expect(Integrations::Aggregator::Taxes::Invoices::CreateDraftService).to have_received(:call).twice
        expect(Integrations::Aggregator::Taxes::Invoices::CreateDraftService)
          .to have_received(:call).with(hash_including(invoice: having_attributes(issuing_date: Date.new(2027, 2, 1))))
      end

      it "saves nothing" do
        fee = fees.fetch("Draft")

        expect { result }.not_to change { [Fee.count, Fee::AppliedTax.count, Invoice.count] }
        expect(fee.reload).to have_attributes(amount_cents: 100, taxes_amount_cents: 20)
      end
    end

    context "with two fees on one draft invoice" do
      let(:invoice_total) { 240 }
      let(:invoice_taxes) { 40 }
      let(:fees) { {"First" => make_fee(100, tax: 20, draft_invoice: invoice), "Second" => make_fee(100, tax: 20, draft_invoice: invoice)} }

      context "with one fee covered" do
        let(:coverage) { {"First" => 40} }

        it "re-taxes only the covered fee and caps the invoice from it" do
          expect(tax_by_label).to eq("First" => 10) # min(20% of 60, 10).
          expect(result.invoice_caps).to eq(invoice => 240 - 40 - (20 - 10))
          expect(Integrations::Aggregator::Taxes::Invoices::CreateDraftService).to have_received(:call).once do |fees:, **|
            expect(fees.map(&:sub_total_excluding_taxes_amount_cents)).to eq([60])
          end
        end
      end

      context "with both fees covered" do
        let(:coverage) { {"First" => 40, "Second" => 30} }

        it "re-taxes both in one call and caps the invoice from both" do
          expect(tax_by_label).to eq("First" => 10, "Second" => 10) # min(20% of 60, 10) and min(20% of 70, 10).
          expect(result.invoice_caps).to eq(invoice => 240 - (40 + 30) - ((20 - 10) + (20 - 10)))
          expect(Integrations::Aggregator::Taxes::Invoices::CreateDraftService).to have_received(:call).once
        end
      end
    end

    context "when the provider cannot resolve the taxes" do
      before do
        stub_request(:post, endpoint)
          .to_return(body: File.read(Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/failure_response.json")))
      end

      it "returns the provider failure" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ThirdPartyFailure)
        expect(result.error).to have_attributes(third_party: "anrok", error_code: nil)
      end
    end
  end
end
