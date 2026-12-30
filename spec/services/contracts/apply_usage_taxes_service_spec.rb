# frozen_string_literal: true

require "rails_helper"

describe Contracts::ApplyUsageTaxesService do
  subject(:result) { described_class.call(contract:, fees:, issuing_date:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:, currency: "EUR") }
  let(:contract) { create(:contract, organization:, customer:) }
  let(:issuing_date) { Date.new(2027, 2, 10) }
  let(:rate_card_rate) { create(:rate_card_rate, organization:, rate_card: create(:rate_card, organization:)) }
  let(:amount_cents) { 200 }
  let(:fee) do
    build(:product_fee, invoice: nil, subscription: nil, organization:, billing_entity: customer.billing_entity, rate_card_rate:,
      amount_cents:, precise_amount_cents: amount_cents, amount_currency: "EUR")
  end
  let(:fees) { [fee] }

  context "when the customer is taxed by Lago" do
    before do
      create(:customer_applied_tax, customer:, tax: create(:tax, organization:, rate: 20))
    end

    it "applies the customer taxes to the fees" do
      expect(result).to be_success
      expect(fee).to have_attributes(taxes_amount_cents: 40, taxes_precise_amount_cents: 40) # 20% of 200.
    end

    it "saves nothing" do
      expect { result }.not_to change { [Fee.count, Fee::AppliedTax.count] }
    end
  end

  context "when only the customer's billing entity has taxes" do
    let(:fees) do
      Array.new(3) do
        rate_card_rate = create(:rate_card_rate, organization:, rate_card: create(:rate_card, organization:))
        # As the usage builds them: the billing entity's id, without the record.
        build(:product_fee, invoice: nil, subscription: nil, organization:, billing_entity_id: customer.billing_entity_id, rate_card_rate:,
          amount_cents:, precise_amount_cents: amount_cents, amount_currency: "EUR")
      end
    end

    before do
      create(:billing_entity_applied_tax, billing_entity: customer.billing_entity, tax: create(:tax, organization:, rate: 10))
    end

    it "applies the billing entity taxes to every fee" do
      expect(result).to be_success
      expect(fees.map(&:taxes_amount_cents)).to eq([20, 20, 20]) # 10% of 200 each.
    end

    it "reads each source of taxes once for all the fees" do
      arguments = {contract:, fees:, issuing_date:}
      statements = capture_sql { described_class.call(**arguments) }

      expect(statements.grep(/"rate_cards_taxes"/).size).to eq(1)
      expect(statements.grep(/"contracts_taxes"/).size).to eq(1)
      expect(statements.grep(/"customers_taxes"/).size).to eq(1)
      expect(statements.grep(/"billing_entities_taxes"/).size).to eq(1)
    end
  end

  context "when the contract's catalog plan has taxes" do
    let(:catalog_plan) { create(:catalog_plan, organization:) }
    let(:contract) { create(:contract, organization:, customer:, catalog_plan:) }
    let(:fees) do
      Array.new(3) do
        rate_card_rate = create(:rate_card_rate, organization:, rate_card: create(:rate_card, organization:))
        build(:product_fee, invoice: nil, subscription: nil, organization:, billing_entity_id: customer.billing_entity_id, rate_card_rate:,
          amount_cents:, precise_amount_cents: amount_cents, amount_currency: "EUR")
      end
    end

    before do
      create(:plan_applied_tax, organization:, plan: nil, catalog_plan:, tax: create(:tax, organization:, rate: 20))
      create(:billing_entity_applied_tax, billing_entity: customer.billing_entity, tax: create(:tax, organization:, rate: 10))
    end

    it "applies the catalog plan taxes, as the invoice does" do
      expect(result).to be_success
      expect(fees.map(&:taxes_amount_cents)).to eq([40, 40, 40]) # 20% of 200 each, not the billing entity's 10%.
    end

    context "when the contract doesn't follow its plan" do
      let(:contract) { create(:contract, organization:, customer:, catalog_plan:, sync_from_plan: false) }

      it "applies the billing entity taxes, as the invoice does" do
        expect(result).to be_success
        expect(fees.map(&:taxes_amount_cents)).to eq([20, 20, 20]) # 10% of 200 each, not the plan's 20%.
      end
    end

    it "reads the catalog plan taxes once for all the fees" do
      arguments = {contract:, fees:, issuing_date:}
      statements = capture_sql { described_class.call(**arguments) }

      expect(statements.grep(/"plans_taxes"/).size).to eq(1)
    end
  end

  context "when the contract has taxes" do
    let(:catalog_plan) { create(:catalog_plan, organization:) }
    let(:contract) { create(:contract, organization:, customer:, catalog_plan:) }
    let(:fees) do
      Array.new(3) do
        rate_card_rate = create(:rate_card_rate, organization:, rate_card: create(:rate_card, organization:))
        build(:product_fee, invoice: nil, subscription: nil, organization:, billing_entity_id: customer.billing_entity_id, rate_card_rate:,
          amount_cents:, precise_amount_cents: amount_cents, amount_currency: "EUR")
      end
    end

    before do
      create(:contract_applied_tax, contract:, tax: create(:tax, organization:, rate: 5))
      create(:plan_applied_tax, organization:, plan: nil, catalog_plan:, tax: create(:tax, organization:, rate: 20))
    end

    it "applies the contract taxes, not its plan's, as the invoice does" do
      expect(result).to be_success
      expect(fees.map(&:taxes_amount_cents)).to eq([10, 10, 10]) # 5% of 200 each, not the plan's 20%.
    end

    it "reads the contract taxes once for all the fees" do
      arguments = {contract:, fees:, issuing_date:}
      statements = capture_sql { described_class.call(**arguments) }

      expect(statements.grep(/"contracts_taxes"/).size).to eq(1)
    end
  end

  context "when a fee carries no billing entity" do
    let(:fee) do
      build(:product_fee, invoice: nil, subscription: nil, organization:, billing_entity: nil, rate_card_rate:,
        amount_cents:, precise_amount_cents: amount_cents, amount_currency: "EUR")
    end

    before do
      create(:billing_entity_applied_tax, billing_entity: customer.billing_entity, tax: create(:tax, organization:, rate: 10))
    end

    it "applies the contract's billing entity taxes, as the invoice does" do
      expect(result).to be_success
      expect(fee).to have_attributes(taxes_amount_cents: 20) # 10% of 200.
    end
  end

  context "when the customer is linked to a tax provider" do
    let(:integration) { create(:anrok_integration, organization:) }
    let(:endpoint) { "https://api.nango.dev/action/trigger" }

    before do
      create(:anrok_customer, integration:, customer:)
      create(:netsuite_collection_mapping, integration:, mapping_type: :fallback_item,
        settings: {external_id: "1", external_account_code: "11", external_name: ""})
      create(:customer_applied_tax, customer:, tax: create(:tax, organization:, rate: 20))
      allow(Integrations::Aggregator::Taxes::Invoices::CreateDraftService).to receive(:call).and_call_original

      stub_request(:post, endpoint).to_return do |request|
        response = JSON.parse(File.read(Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/success_response.json")))
        provider_fee = response["succeededInvoices"].first["fees"].last
        response["succeededInvoices"].first["fees"] = JSON.parse(request.body)["input"].first["fees"].map do |item|
          provider_fee.deep_dup.tap do |row|
            row["item_key"] = item["item_key"]
            row["amount_cents"] = item["amount_cents"]
            row["tax_amount_cents"] = 17
            row["tax_breakdown"].first["tax_amount"] = 17
          end
        end

        {body: response.to_json}
      end
    end

    it "takes the taxes from the provider alone, with an exact answer" do
      expect(result).to be_success
      expect(fee).to have_attributes(taxes_amount_cents: 17)
      expect(Integrations::Aggregator::Taxes::Invoices::CreateDraftService).to have_received(:call) do |invoice:, fees:, reuse_tax_rates:|
        expect(invoice).to be_new_record
        expect(invoice).to have_attributes(customer:, currency: contract.currency, issuing_date:)
        expect(fees).to eq([fee])
        expect(reuse_tax_rates).to be(false)
      end
    end

    it "saves nothing" do
      expect { result }.not_to change { [Fee.count, Fee::AppliedTax.count, Invoice.count] }
    end

    context "when cached tax rates may be reused" do
      subject(:result) { described_class.call(contract:, fees:, issuing_date:, reuse_tax_rates: true) }

      it "passes the reuse to the provider draft call" do
        expect(result).to be_success
        expect(Integrations::Aggregator::Taxes::Invoices::CreateDraftService).to have_received(:call)
          .with(hash_including(reuse_tax_rates: true))
      end
    end

    context "when no fee is taxable" do
      let(:amount_cents) { 0 }

      it "calls no provider and leaves the fees untaxed" do
        expect(result).to be_success
        expect(fee).to have_attributes(taxes_amount_cents: 0)
        expect(WebMock).not_to have_requested(:post, endpoint)
      end
    end

    context "when the provider cannot resolve the taxes" do
      before do
        stub_request(:post, endpoint)
          .to_return(body: File.read(Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/failure_response.json")))
      end

      it "returns a failure of the provider and leaves the fees untaxed" do
        expect(result.error).to be_a(BaseService::ThirdPartyFailure)
        expect(result.error).to have_attributes(third_party: "anrok", error_code: nil, error_message: "taxDateTooFarInFuture: Service failure")
        expect(fee).to have_attributes(taxes_amount_cents: 0)
        expect(fee.applied_taxes).to be_empty
      end
    end

    context "when the provider throttles the request" do
      before do
        allow(Throttling).to receive(:for).with(:anrok).and_return(instance_double(Throttling::Base, check: false))
      end

      it "raises the throttling error without calling the provider" do
        expect { result }.to raise_error(BaseService::ThrottlingError)
        expect(WebMock).not_to have_requested(:post, endpoint)
      end
    end

    context "when the provider's request limit is reached" do
      before do
        stub_request(:post, endpoint).to_return(status: 429, body: {error: {code: "SSS_REQUEST_LIMIT_EXCEEDED"}}.to_json)
      end

      it "raises the request limit error" do
        expect { result }.to raise_error(Integrations::Aggregator::RequestLimitError)
      end
    end

    context "when the provider fails with a transient error" do
      before { stub_request(:post, endpoint).to_raise(Net::ReadTimeout) }

      it "raises it and leaves the fees untaxed" do
        expect { result }.to raise_error(Integrations::Aggregator::TimeoutError)
        expect(fee).to have_attributes(taxes_amount_cents: 0)
      end
    end
  end
end
