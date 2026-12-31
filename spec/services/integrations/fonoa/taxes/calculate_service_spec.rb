# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Fonoa::Taxes::CalculateService do
  subject(:result) { described_class.call(invoice:, fees:) }

  let(:organization) { create(:organization) }
  let(:billing_entity) { create(:billing_entity, organization:, code: "entity_fr", country: "FR") }
  let(:integration) { create(:fonoa_integration, organization:) }
  let(:customer) { create(:customer, organization:, billing_entity:, country: "FR", timezone: "Europe/Paris") }
  let(:currency) { "EUR" }
  let(:invoice_type) { :subscription }
  let(:invoice) { create(:invoice, organization:, billing_entity:, customer:, currency:, invoice_type:) }
  let(:fee_amounts) { [10_000, 5_000] }
  let(:fees) do
    fee_amounts.map do |cents|
      create(:fee, invoice:, organization:, billing_entity:, amount_cents: cents, taxes_amount_cents: 0)
    end
  end
  let(:tax_code) { "fs_0504020000" }
  let(:calculations_url) { "https://api-demo.fonoa.com/tax/v2/calculations" }
  let(:json_headers) { {"Content-Type" => "application/json"} }
  let(:line_ids) { fees.sort_by { |fee| [fee.created_at, fee.id] }.map(&:id) }
  let(:total_net) { "150.00" }
  let(:items) do
    [
      {id: line_ids[0], indirect_tax_amount: "20.00", tax_breakdown: [{name: "VAT", rate: "0.2", amount: "20.00", type: "vat"}]},
      {id: line_ids[1], indirect_tax_amount: "10.00", tax_breakdown: [{name: "VAT", rate: "0.2", amount: "10.00", type: "vat"}]}
    ]
  end
  let(:total_taxes) { [{type: "indirect", tax_type: "VAT", amount: format("%.2f", items.sum { it[:indirect_tax_amount].to_d })}] }
  let(:calculation_response) do
    {data: {id: "calc_1", result: {total_net:, total_taxes:, items:}}}.to_json
  end

  before do
    # An unsaved customer carries its link in memory.
    create(:fonoa_customer, integration:, customer:) if customer.persisted?
    create(:fonoa_collection_mapping, integration:, mapping_type: :fallback_item, settings: {external_id: tax_code, external_name: "SaaS"})
    stub_request(:post, calculations_url).to_return(status: 200, body: calculation_response, headers: json_headers)
  end

  it "maps the fees" do
    expect(result).to be_success
    expect(result.fees.map { |tax| [tax.item_id, tax.amount_cents, tax.tax_amount_cents] })
      .to eq(line_ids.zip([10_000, 5_000], [2_000, 1_000]))
    expect(WebMock).to have_requested(:post, calculations_url).once
  end

  it "sends a draft calculation and stores nothing" do
    result

    expect(WebMock).to have_requested(:post, calculations_url).with { |req|
      transaction = JSON.parse(req.body)["transaction"]
      !transaction.key?("id") && transaction["description"] == "lago_invoice:#{invoice.id}"
    }
    expect(IntegrationResource.where(syncable: invoice)).to be_empty
  end

  context "with the cache", cache: :memory do
    def calculate_again
      described_class.call(invoice: Invoice.find(invoice.id), fees:)
    end

    it "serves a second identical call from the cache" do
      expect(result).to be_success
      second = calculate_again

      expect(second.fees.map { |tax| [tax.item_id, tax.amount_cents, tax.tax_amount_cents] })
        .to eq(line_ids.zip([10_000, 5_000], [2_000, 1_000]))
      expect(WebMock).to have_requested(:post, calculations_url).once
    end

    it "serves recreated fees from the cache with their own ids" do
      expect(result).to be_success
      invoice.fees.destroy_all
      new_fees = fees.map.with_index do |fee, index|
        create(
          :fee,
          invoice:,
          organization:,
          billing_entity:,
          amount_cents: fee.amount_cents,
          taxes_amount_cents: 0,
          invoice_display_name: fee.invoice_display_name,
          created_at: index.minutes.from_now
        )
      end

      second = described_class.call(invoice: Invoice.find(invoice.id), fees: new_fees)

      expect(new_fees.map(&:id) & line_ids).to be_empty
      expect(second.fees.map { |tax| [tax.item_id, tax.item_key, tax.amount_cents, tax.tax_amount_cents] })
        .to eq(new_fees.map(&:id).zip(new_fees.map(&:item_key), [10_000, 5_000], [2_000, 1_000]))
      expect(WebMock).to have_requested(:post, calculations_url).once
    end

    it "asks Fonoa again when the integration settings change" do
      result
      integration.update!(lookup_enabled: true)

      expect(calculate_again).to be_success
      expect(WebMock).to have_requested(:post, calculations_url).twice
    end

    context "when Fonoa refuses the request" do
      before { stub_request(:post, calculations_url).to_return(status: 400, body: {message: "bad"}.to_json) }

      it "does not store the refusal" do
        result

        expect(calculate_again.error.code).to eq("validation")
        expect(WebMock).to have_requested(:post, calculations_url).twice
      end
    end

    context "when the mapper refuses the answer" do
      let(:total_net) { "149.99" }

      it "does not store the answer" do
        result

        expect(calculate_again.error.code).to eq("amount_mismatch")
        expect(WebMock).to have_requested(:post, calculations_url).twice
      end
    end
  end

  context "when the customer is not stored" do
    let(:customer) do
      build(:customer, organization:, billing_entity:, country: "FR", timezone: "Europe/Paris").tap do |customer|
        customer.integration_customers << build(:fonoa_customer, integration:, customer:)
      end
    end
    let(:invoice) { build(:invoice, organization:, billing_entity:, customer:, currency:) }
    let(:fees) do
      fee_amounts.map { |cents| build(:fee, invoice:, organization:, billing_entity:, amount_cents: cents, taxes_amount_cents: 0) }
    end
    let(:line_ids) { %w[1 2] }

    it "reads the link in memory and sends lago_draft" do
      expect(result).to be_success
      expect(result.fees.map(&:tax_amount_cents)).to eq([2_000, 1_000])
      expect(WebMock).to have_requested(:post, calculations_url)
        .with { |req| JSON.parse(req.body)["transaction"]["description"] == "lago_draft" }
    end
  end

  context "when the customer has no Fonoa link" do
    before { IntegrationCustomers::FonoaCustomer.delete_all }

    it "returns no fee and sends nothing" do
      expect(result).to be_success
      expect(result.fees).to eq([])
      expect(WebMock).not_to have_requested(:post, calculations_url)
    end
  end

  context "when there is no fee" do
    let(:fees) { [] }

    it "returns no fee and sends nothing" do
      expect(result).to be_success
      expect(result.fees).to eq([])
      expect(WebMock).not_to have_requested(:post, calculations_url)
    end
  end

  context "when no fee has an amount" do
    let(:total_net) { "0.00" }
    let(:fees) do
      # The second fee is created first, so the order of the list is not the order of creation.
      later = create(:fee, invoice:, organization:, billing_entity:, amount_cents: 0, taxes_amount_cents: 0, created_at: 1.minute.ago)
      earlier = create(:fee, invoice:, organization:, billing_entity:, amount_cents: 0, taxes_amount_cents: 0, created_at: 2.minutes.ago)
      [later, earlier]
    end
    let(:items) { [{id: fees.last.id, indirect_tax_amount: "0.00", tax_breakdown: []}] }

    it "sends only the earliest created fee" do
      expect(result).to be_success

      expect(WebMock).to have_requested(:post, calculations_url)
        .with { |req| JSON.parse(req.body)["transaction"]["items"].pluck("id") == [fees.last.id] }.once
    end
  end

  context "when one of the fees has no amount" do
    let(:fee_amounts) { [10_000, 0] }
    let(:total_net) { "100.00" }
    let(:items) do
      [{id: fees.first.id, indirect_tax_amount: "20.00", tax_breakdown: [{name: "VAT", rate: "0.2", amount: "20.00", type: "vat"}]}]
    end

    it "sends and maps only the fee with an amount" do
      expect(result).to be_success
      expect(result.fees.map { |tax| [tax.item_id, tax.tax_amount_cents] }).to eq([[fees.first.id, 2_000]])
      expect(WebMock).to have_requested(:post, calculations_url)
        .with { |req| JSON.parse(req.body)["transaction"]["items"].pluck("id") == [fees.first.id] }.once
    end
  end

  context "when a fee is negative" do
    let(:fee_amounts) { [10_000, -2_000] }
    let(:total_net) { "80.00" }
    let(:items) do
      [
        {id: fees.first.id, indirect_tax_amount: "20.00", tax_breakdown: [{name: "VAT", rate: "0.2", amount: "20.00", type: "vat"}]},
        {id: fees.last.id, indirect_tax_amount: "-4.00", tax_breakdown: [{name: "VAT", rate: "0.2", amount: "-4.00", type: "vat"}]}
      ]
    end

    it "sends a negative line and maps a negative tax" do
      expect(result).to be_success
      expect(result.fees.to_h { |tax| [tax.item_id, tax.tax_amount_cents] }).to eq(fees.first.id => 2_000, fees.last.id => -400)
      expect(WebMock).to have_requested(:post, calculations_url).with { |req|
        JSON.parse(req.body)["transaction"]["items"].to_h { |item| item.values_at("id", "unit_price") } ==
          {fees.first.id => 100.0, fees.last.id => -20.0}
      }.once
    end
  end

  context "with more than 100 taxable fees" do
    let(:fees) do
      subscription = build_stubbed(:subscription, customer:, organization:)
      build_stubbed_list(:fee, 101, invoice:, organization:, billing_entity:, subscription:, amount_cents: 100)
    end

    it "fails with too_many_lines without calling Fonoa and sends the tax error webhook" do
      expect(result).not_to be_success
      expect(result.error.code).to eq("too_many_lines")
      expect(WebMock).not_to have_requested(:post, calculations_url)
      expect(SendWebhookJob).to have_been_enqueued.with(
        "customer.tax_provider_error",
        customer,
        provider: "fonoa",
        provider_code: integration.code,
        provider_error: {message: "Fonoa accepts at most 100 lines per calculation", error_code: "too_many_lines"}
      )
    end
  end

  context "when Fonoa answers a net total that differs from the lines" do
    let(:total_net) { "149.99" }

    it "fails with amount_mismatch and sends the tax error webhook" do
      expect(result).not_to be_success
      expect(result.error.code).to eq("amount_mismatch")
      expect(SendWebhookJob).to have_been_enqueued.with(
        "customer.tax_provider_error",
        customer,
        provider: "fonoa",
        provider_code: integration.code,
        provider_error: {message: "Fonoa net total does not match the lines sent", error_code: "amount_mismatch"}
      )
    end
  end

  context "when the fees have no tax category" do
    before { IntegrationCollectionMappings::FonoaCollectionMapping.where(integration:).delete_all }

    it "fails with tax_category_code_missing without calling Fonoa" do
      expect(result).not_to be_success
      expect(result.error.code).to eq("tax_category_code_missing")
      expect(WebMock).not_to have_requested(:post, calculations_url)
      expect(SendWebhookJob).to have_been_enqueued.with("customer.tax_provider_error", customer, any_args)
    end
  end

  context "when Fonoa answers 400" do
    before { stub_request(:post, calculations_url).to_return(status: 400, body: {message: "bad"}.to_json) }

    it "fails with validation and sends the tax error webhook" do
      expect(result).not_to be_success
      expect(result.error.code).to eq("validation")
      expect(result.error.error_message).to eq("bad")
      expect(SendWebhookJob).to have_been_enqueued.with(
        "customer.tax_provider_error",
        customer,
        provider: "fonoa",
        provider_code: integration.code,
        provider_error: {message: "bad", error_code: "validation"}
      )
    end

    context "when the customer is not stored" do
      let(:customer) do
        build(:customer, organization:, billing_entity:, country: "FR", timezone: "Europe/Paris").tap do |customer|
          customer.integration_customers << build(:fonoa_customer, integration:, customer:)
        end
      end
      let(:invoice) { build(:invoice, organization:, billing_entity:, customer:, currency:) }
      let(:fees) { [build(:fee, invoice:, organization:, billing_entity:, amount_cents: 100)] }

      it "fails without sending the webhook" do
        expect(result.error.code).to eq("validation")
        expect(SendWebhookJob).not_to have_been_enqueued
      end
    end

    context "when the invoice is a credit purchase" do
      let(:invoice_type) { :credit_purchase }

      it "fails without sending the webhook" do
        expect(result.error.code).to eq("validation")
        expect(SendWebhookJob).not_to have_been_enqueued
      end
    end
  end

  context "when Fonoa answers 401" do
    before { stub_request(:post, calculations_url).to_return(status: 401, body: "{}") }

    it "fails with invalid_api_key" do
      expect(result).not_to be_success
      expect(result.error.code).to eq("invalid_api_key")
    end
  end

  context "when Fonoa answers 503" do
    before { stub_request(:post, calculations_url).to_return(status: 503, body: "") }

    it "raises a transient error without sending the webhook" do
      expect { result }.to raise_error(Integrations::Fonoa::TransientError)
      expect(SendWebhookJob).not_to have_been_enqueued
    end
  end

  context "when Fonoa answers 429" do
    before { stub_request(:post, calculations_url).to_return(status: 429, body: "") }

    it "raises a throttling error" do
      expect { result }.to raise_error(BaseService::ThrottlingError)
    end
  end
end
