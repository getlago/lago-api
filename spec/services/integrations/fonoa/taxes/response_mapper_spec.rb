# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Fonoa::Taxes::ResponseMapper do
  subject(:mapper) { described_class.new(payload:, calculation:) }

  let(:organization) { create(:organization) }
  let(:billing_entity) { create(:billing_entity, organization:, country: "FR") }
  let(:integration) { create(:fonoa_integration, organization:) }
  let(:customer) { create(:customer, organization:, billing_entity:, country: "FR") }
  let(:integration_customer) { create(:fonoa_customer, integration:, customer:) }
  let(:currency) { "EUR" }
  let(:invoice) { create(:invoice, organization:, billing_entity:, customer:, currency:) }
  let(:fee_amounts) { [10_000, 5_000, 3_000] }
  let(:fees) do
    fee_amounts.map { |cents| build(:fee, invoice:, organization:, billing_entity:, amount_cents: cents) }
  end
  let(:tax_code) { "fs_0504020000" }
  let(:payload) { Integrations::Fonoa::Taxes::Payload.new(integration:, integration_customer:, invoice:, fees:) }

  let(:response_items) do
    [
      response_item("1", net: 100, tax: 20),
      response_item("2", net: 50, tax: 10),
      response_item("3", net: 30, tax: 6)
    ]
  end
  let(:result_overrides) { {} }
  let(:calculation) do
    {
      "data" => {
        "id" => "calc_1",
        "result" => {
          "items" => response_items,
          "total_gross" => BigDecimal("216"),
          "total_net" => BigDecimal("180"),
          "total_indirect_tax_amount" => BigDecimal("36"),
          "total_taxes" => [{"type" => "indirect", "tax_type" => "VAT", "amount" => response_items.sum { it["indirect_tax_amount"] }}]
        }.merge(result_overrides)
      }
    }
  end

  def response_item(id, net:, tax:, rate: BigDecimal("0.2"), breakdown: nil)
    {
      "id" => id,
      "net_amount" => BigDecimal(net.to_s),
      "indirect_tax_amount" => BigDecimal(tax.to_s),
      "tax_breakdown" => breakdown || [
        {"type" => "indirect", "tax_type" => "VAT", "name" => "TVA", "rate" => rate, "amount" => BigDecimal(tax.to_s)}
      ]
    }
  end

  before do
    create(:fonoa_collection_mapping, integration:, mapping_type: :fallback_item, settings: {external_id: tax_code, external_name: "SaaS"})
    allow(Sentry).to receive(:capture_message)
    allow(Yabeda.tax_providers.invariant_mismatch_total).to receive(:increment)
  end

  describe "#call" do
    subject(:results) { mapper.call }

    def expected_result(fee, cents, tax_cents)
      Integrations::Aggregator::Taxes::TaxResult.new(
        item_key: fee.item_key,
        item_id: fee.id || fee.item_id,
        item_code: tax_code,
        amount_cents: cents,
        tax_amount_cents: tax_cents,
        tax_breakdown: [
          Integrations::Aggregator::Taxes::TaxResult::TaxBreakdownItem.new(
            name: "TVA", rate: "0.2", tax_amount: tax_cents, type: "indirect", allocated_amount_cents: tax_cents
          )
        ]
      )
    end

    it "maps the worked example to one tax result per line" do
      # 20 * 100 = 2000, 10 * 100 = 1000, 6 * 100 = 600 cents of tax
      expect(results).to eq(
        [
          expected_result(fees[0], 10_000, 2000),
          expected_result(fees[1], 5_000, 1000),
          expected_result(fees[2], 3_000, 600)
        ]
      )
    end

    it "returns Integer cents" do
      expect(results.flat_map { |r| [r.tax_amount_cents, *r.tax_breakdown.map(&:tax_amount)] }).to all(be_a(Integer))
    end

    it "counts no invariant mismatch" do
      results

      expect(Yabeda.tax_providers.invariant_mismatch_total).not_to have_received(:increment)
    end

    context "when total_indirect_tax_amount is missing" do
      let(:result_overrides) { {"total_indirect_tax_amount" => nil} }

      it "maps" do
        expect(results.map(&:tax_amount_cents)).to eq([2000, 1000, 600])
      end
    end

    context "when the tax name is blank" do
      let(:response_items) do
        [
          response_item("1", net: 100, tax: 20, breakdown: [{"type" => "indirect", "tax_type" => "VAT", "name" => nil, "rate" => BigDecimal("0.2"), "amount" => BigDecimal("20")}]),
          response_item("2", net: 50, tax: 10),
          response_item("3", net: 30, tax: 6)
        ]
      end

      it "falls back to the tax type" do
        expect(results.first.tax_breakdown.first.name).to eq("VAT")
      end
    end

    context "when the results are applied to a saved invoice" do
      let(:fees) do
        fee_amounts.map { |cents| create(:fee, invoice:, organization:, billing_entity:, amount_cents: cents, taxes_amount_cents: 0) }
      end
      let(:response_items) do
        line_ids = payload.lines.map(&:line_id)
        [
          response_item(line_ids[0], net: 100, tax: 20),
          response_item(line_ids[1], net: 50, tax: 10),
          response_item(line_ids[2], net: 30, tax: 6)
        ]
      end

      before { integration_customer }

      # The invoice service keys taxes on the rate it reads as a fraction, the fee service on rate * 100.
      it "gives the invoice and its fees the same tax rate" do
        results = mapper.call
        invoice.fees.reload.each do |fee|
          Fees::ApplyProviderTaxesService.call!(fee:, fee_taxes: results.find { it.item_id == fee.id })
        end
        Invoices::ApplyProviderTaxesService.call!(invoice:, provider_taxes: results)

        expect(invoice.applied_taxes.map { [it.tax_code, it.tax_rate, it.amount_cents] }).to eq([["tva", 20.0, 3_600]])
        expect(invoice.fees.flat_map(&:applied_taxes).map(&:tax_rate)).to eq([20.0, 20.0, 20.0])
        expect(invoice.taxes_amount_cents).to eq(3_600) # 20.00 + 10.00 + 6.00
      end
    end

    context "when the tax is zero (customer in Japan)" do
      let(:response_items) do
        [
          response_item("1", net: 100, tax: 0, rate: BigDecimal("0")),
          response_item("2", net: 50, tax: 0, rate: BigDecimal("0")),
          response_item("3", net: 30, tax: 0, rate: BigDecimal("0"))
        ]
      end
      let(:result_overrides) { {"total_indirect_tax_amount" => nil} }

      it "maps to zero tax with one breakdown item at zero" do
        expect(results.first).to eq(
          Integrations::Aggregator::Taxes::TaxResult.new(
            item_key: fees[0].item_key,
            item_id: fees[0].item_id,
            item_code: tax_code,
            amount_cents: 10_000,
            tax_amount_cents: 0,
            tax_breakdown: [
              Integrations::Aggregator::Taxes::TaxResult::TaxBreakdownItem.new(
                name: "TVA", rate: "0.0", tax_amount: 0, type: "indirect", allocated_amount_cents: 0
              )
            ]
          )
        )
      end
    end

    context "when the breakdown is empty" do
      let(:response_items) do
        [
          response_item("1", net: 100, tax: 0, breakdown: []),
          response_item("2", net: 50, tax: 0, breakdown: []),
          response_item("3", net: 30, tax: 0, breakdown: [])
        ]
      end

      it "returns a result without breakdown items" do
        expect(results.map(&:tax_breakdown)).to eq([[], [], []])
      end
    end

    context "when the response has an extra unknown line" do
      let(:response_items) do
        [
          response_item("1", net: 100, tax: 20),
          response_item("2", net: 50, tax: 10),
          response_item("3", net: 30, tax: 6),
          response_item("unknown", net: 0, tax: 0)
        ]
      end

      it "ignores it" do
        expect(results.size).to eq(3)
      end
    end

    context "when a payload line is missing from the response" do
      let(:response_items) { [response_item("1", net: 100, tax: 20), response_item("2", net: 50, tax: 10)] }

      # The net total still matches, so the line check is the one that fires
      it "raises fee_missing_from_tax_response" do
        expect { results }.to raise_error(Integrations::Fonoa::Taxes::Error) { |e| expect(e.code).to eq("fee_missing_from_tax_response") }
      end
    end

    context "when the net total differs from the lines sent" do
      let(:result_overrides) { {"total_net" => BigDecimal("180.01")} }

      it "raises amount_mismatch and reports I2 without amounts" do
        expect { results }.to raise_error(Integrations::Fonoa::Taxes::Error) { |e| expect(e.code).to eq("amount_mismatch") }
        expect(Sentry).to have_received(:capture_message)
          .with(kind_of(String), level: :warning, extra: {check: "I2", invoice_id: invoice.id, integration_id: integration.id})
        expect(Yabeda.tax_providers.invariant_mismatch_total).to have_received(:increment).with({provider: "fonoa", invariant: "I2"})
      end
    end

    context "when total_taxes is missing" do
      let(:result_overrides) { {"total_taxes" => nil} }

      it "raises amount_mismatch" do
        expect { results }.to raise_error(Integrations::Fonoa::Taxes::Error) { |e| expect(e.code).to eq("amount_mismatch") }
      end
    end

    context "when total_net is missing" do
      let(:result_overrides) { {"total_net" => nil} }

      it "raises amount_mismatch" do
        expect { results }.to raise_error(Integrations::Fonoa::Taxes::Error) { |e| expect(e.code).to eq("amount_mismatch") }
      end
    end

    context "when a tax amount has 3 decimals" do
      let(:response_items) do
        [
          response_item("1", net: 100, tax: "20.005", breakdown: [{"type" => "indirect", "tax_type" => "VAT", "name" => "TVA", "rate" => BigDecimal("0.2"), "amount" => BigDecimal("20.005")}]),
          response_item("2", net: 50, tax: 10),
          response_item("3", net: 30, tax: 6)
        ]
      end

      it "raises amount_mismatch with the rounding message and reports I3" do
        expect { results }.to raise_error(Integrations::Fonoa::Taxes::Error, "Fonoa tax amount is not a whole number of the currency's smallest unit") { |e| expect(e.code).to eq("amount_mismatch") }
        expect(Sentry).to have_received(:capture_message)
          .with(kind_of(String), level: :warning, extra: {check: "I3", invoice_id: invoice.id, integration_id: integration.id})
        expect(Yabeda.tax_providers.invariant_mismatch_total).to have_received(:increment).with({provider: "fonoa", invariant: "I3"})
      end
    end

    context "when the breakdown does not add up to the line tax" do
      let(:response_items) do
        [
          response_item("1", net: 100, tax: 20, breakdown: [{"type" => "indirect", "tax_type" => "VAT", "name" => "TVA", "rate" => BigDecimal("0.2"), "amount" => BigDecimal("19.99")}]),
          response_item("2", net: 50, tax: 10),
          response_item("3", net: 30, tax: 6)
        ]
      end

      it "raises amount_mismatch and counts an I3 mismatch" do
        expect { results }.to raise_error(Integrations::Fonoa::Taxes::Error, "Fonoa tax amount is not a whole number of the currency's smallest unit")
        expect(Yabeda.tax_providers.invariant_mismatch_total).to have_received(:increment).with({provider: "fonoa", invariant: "I3"})
      end
    end

    context "when a breakdown entry has no rate" do
      let(:response_items) do
        [
          response_item("1", net: 100, tax: 20, breakdown: [{"type" => "indirect", "tax_type" => "VAT", "name" => "TVA", "rate" => nil, "amount" => BigDecimal("20")}]),
          response_item("2", net: 50, tax: 10),
          response_item("3", net: 30, tax: 6)
        ]
      end

      it "raises amount_mismatch and reports I4" do
        expect { results }.to raise_error(Integrations::Fonoa::Taxes::Error, "Fonoa tax breakdown entries must have a rate and a name") { |e| expect(e.code).to eq("amount_mismatch") }
        expect(Sentry).to have_received(:capture_message)
          .with(kind_of(String), level: :warning, extra: {check: "I4", invoice_id: invoice.id, integration_id: integration.id})
        expect(Yabeda.tax_providers.invariant_mismatch_total).not_to have_received(:increment)
      end
    end

    context "when a breakdown entry has neither a name nor a tax type" do
      let(:response_items) do
        [
          response_item("1", net: 100, tax: 20, breakdown: [{"type" => "indirect", "tax_type" => nil, "name" => "", "rate" => BigDecimal("0.2"), "amount" => BigDecimal("20")}]),
          response_item("2", net: 50, tax: 10),
          response_item("3", net: 30, tax: 6)
        ]
      end

      it "raises amount_mismatch and reports I4" do
        expect { results }.to raise_error(Integrations::Fonoa::Taxes::Error, "Fonoa tax breakdown entries must have a rate and a name") { |e| expect(e.code).to eq("amount_mismatch") }
        expect(Sentry).to have_received(:capture_message)
          .with(kind_of(String), level: :warning, extra: {check: "I4", invoice_id: invoice.id, integration_id: integration.id})
      end
    end

    context "when a tax amount is not a number" do
      let(:response_items) do
        [
          response_item("1", net: 100, tax: 20, breakdown: [{"type" => "indirect", "tax_type" => "VAT", "name" => "TVA", "rate" => BigDecimal("0.2"), "amount" => "twenty"}]),
          response_item("2", net: 50, tax: 10),
          response_item("3", net: 30, tax: 6)
        ]
      end

      it "raises amount_mismatch and reports I6" do
        expect { results }.to raise_error(Integrations::Fonoa::Taxes::Error, "Fonoa answer has an amount that is not a number") { |e| expect(e.code).to eq("amount_mismatch") }
        expect(Sentry).to have_received(:capture_message)
          .with(kind_of(String), level: :warning, extra: {check: "I6", invoice_id: invoice.id, integration_id: integration.id})
      end
    end

    [
      ["an empty rate", {"rate" => ""}],
      ["an empty tax amount", {"amount" => ""}],
      ["a NaN tax amount", {"amount" => "NaN"}],
      ["an infinite rate", {"rate" => "Infinity"}]
    ].each do |label, override|
      context "when a breakdown entry has #{label}" do
        let(:response_items) do
          entry = {"type" => "indirect", "tax_type" => "VAT", "name" => "TVA", "rate" => BigDecimal("0.2"), "amount" => BigDecimal("20")}.merge(override)
          [
            response_item("1", net: 100, tax: 20, breakdown: [entry]),
            response_item("2", net: 50, tax: 10),
            response_item("3", net: 30, tax: 6)
          ]
        end

        it "raises amount_mismatch and reports I6" do
          expect { results }.to raise_error(Integrations::Fonoa::Taxes::Error, "Fonoa answer has an amount that is not a number") { |e| expect(e.code).to eq("amount_mismatch") }
          expect(Sentry).to have_received(:capture_message)
            .with(kind_of(String), level: :warning, extra: {check: "I6", invoice_id: invoice.id, integration_id: integration.id})
        end
      end
    end

    ["", "NaN"].each do |total_net|
      context "when total_net is #{total_net.inspect}" do
        let(:result_overrides) { {"total_net" => total_net} }

        it "raises amount_mismatch and reports I6" do
          expect { results }.to raise_error(Integrations::Fonoa::Taxes::Error) { |e| expect(e.code).to eq("amount_mismatch") }
          expect(Sentry).to have_received(:capture_message)
            .with(kind_of(String), level: :warning, extra: {check: "I6", invoice_id: invoice.id, integration_id: integration.id})
        end
      end
    end

    context "with a us line taxed by its state and its county" do
      let(:fee_amounts) { [10_000] }
      let(:line_tax) { "6.25" }
      let(:response_items) do
        [
          response_item("1", net: 100, tax: line_tax, breakdown: [
            {"type" => "indirect", "tax_type" => "SALES_TAX", "name" => "State", "rate" => BigDecimal("0.05"), "amount" => BigDecimal("5.00")},
            {"type" => "indirect", "tax_type" => "SALES_TAX", "name" => "County", "rate" => BigDecimal("0.0125"), "amount" => BigDecimal("1.25")}
          ])
        ]
      end
      let(:result_overrides) { {"total_net" => BigDecimal("100"), "total_indirect_tax_amount" => BigDecimal("6.25")} }

      it "maps each breakdown entry" do
        # 5.00 + 1.25 = 6.25, so 625 cents
        expect(results).to eq(
          [
            Integrations::Aggregator::Taxes::TaxResult.new(
              item_key: fees[0].item_key,
              item_id: fees[0].item_id,
              item_code: tax_code,
              amount_cents: 10_000,
              tax_amount_cents: 625,
              tax_breakdown: [
                Integrations::Aggregator::Taxes::TaxResult::TaxBreakdownItem.new(
                  name: "State", rate: "0.05", tax_amount: 500, type: "indirect", allocated_amount_cents: 500
                ),
                Integrations::Aggregator::Taxes::TaxResult::TaxBreakdownItem.new(
                  name: "County", rate: "0.0125", tax_amount: 125, type: "indirect", allocated_amount_cents: 125
                )
              ]
            )
          ]
        )
      end

      context "when the entries do not add up to the line tax" do
        let(:line_tax) { "6.24" }

        it "raises amount_mismatch" do
          expect { results }.to raise_error(Integrations::Fonoa::Taxes::Error, "Fonoa tax amount is not a whole number of the currency's smallest unit")
        end
      end
    end

    context "with 3 lines of 10.03 at 20% and a total of 6.02" do
      let(:fee_amounts) { [1003, 1003, 1003] }
      let(:response_items) do
        # 10.03 * 0.2 = 2.006, rounded per breakdown to 2.01
        %w[1 2 3].map { |id| response_item(id, net: "10.03", tax: "2.01") }
      end
      let(:result_overrides) { {"total_net" => BigDecimal("30.09")} }

      it "gives 201 cents per line" do
        expect(results.map(&:tax_amount_cents)).to eq([201, 201, 201])
      end

      context "when the tax total is 6.02" do
        let(:result_overrides) do
          {"total_net" => BigDecimal("30.09"), "total_taxes" => [{"type" => "indirect", "tax_type" => "VAT", "amount" => BigDecimal("6.02")}]}
        end

        it "keeps the line taxes" do
          # 3 * 201 = 603 cents on the lines, 602 in the total: within one cent per line
          expect(results.map(&:tax_amount_cents)).to eq([201, 201, 201])
          expect(Sentry).not_to have_received(:capture_message)
        end
      end

      context "when the tax total differs by more than one cent per line" do
        let(:result_overrides) do
          {"total_net" => BigDecimal("30.09"), "total_taxes" => [{"type" => "indirect", "tax_type" => "VAT", "amount" => BigDecimal("5.99")}]}
        end

        it "raises amount_mismatch and reports I5" do
          # 603 cents on the lines, 599 in the total: 4 cents for 3 lines
          expect { results }.to raise_error(Integrations::Fonoa::Taxes::Error, "Fonoa tax total does not match the line taxes")
          expect(Sentry).to have_received(:capture_message)
            .with(kind_of(String), level: :warning, extra: {check: "I5", invoice_id: invoice.id, integration_id: integration.id})
        end
      end
    end

    context "with a currency without subunit" do
      let(:currency) { "JPY" }
      let(:fee_amounts) { [1000] }
      let(:response_items) { [response_item("1", net: 1000, tax: 100)] }
      let(:result_overrides) { {"total_net" => BigDecimal("1000")} }

      it "maps whole units" do
        expect(results.first.tax_amount_cents).to eq(100)
      end

      context "when the tax is not a whole unit" do
        let(:response_items) do
          [response_item("1", net: 1000, tax: "986.6", breakdown: [{"type" => "indirect", "tax_type" => "VAT", "name" => "VAT", "rate" => BigDecimal("0.1"), "amount" => BigDecimal("986.6")}])]
        end

        it "raises amount_mismatch" do
          expect { results }.to raise_error(Integrations::Fonoa::Taxes::Error, "Fonoa tax amount is not a whole number of the currency's smallest unit")
        end
      end
    end
  end
end
