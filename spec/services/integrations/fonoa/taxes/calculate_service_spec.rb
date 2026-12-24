# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Fonoa::Taxes::CalculateService do
  subject(:result) { described_class.call(invoice:, fees:, finalized:) }

  let(:organization) { create(:organization) }
  let(:billing_entity) { create(:billing_entity, organization:, code: "entity_fr", country: "FR") }
  let(:integration) { create(:fonoa_integration, organization:) }
  let(:customer) { create(:customer, organization:, billing_entity:, country: "FR", timezone: "Europe/Paris") }
  let(:currency) { "EUR" }
  let(:subtotal_cents) { 15_000 }
  let(:invoice) do
    create(:invoice, organization:, billing_entity:, customer:, currency:, sub_total_excluding_taxes_amount_cents: subtotal_cents)
  end
  let(:finalized) { false }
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
    create(:fonoa_customer, integration:, customer:)
    create(:fonoa_collection_mapping, integration:, mapping_type: :fallback_item, settings: {external_id: tax_code, external_name: "SaaS"})
    stub_request(:post, calculations_url).to_return(status: 200, body: calculation_response, headers: json_headers)
  end

  it "maps the fees and returns the calculation id" do
    expect(result).to be_success
    expect(result.calculation_id).to eq("calc_1")
    expect(result.fees.map { |tax| [tax.item_id, tax.amount_cents, tax.tax_amount_cents] }).to eq(
      line_ids.zip([10_000, 5_000], [2_000, 1_000]).map { |id, amount, tax| [id_for(id), amount, tax] }
    )
    expect(WebMock).to have_requested(:post, calculations_url).once
  end

  def id_for(line_id)
    fees.find { |fee| fee.id == line_id }.id
  end

  it "omits the transaction id when not finalized" do
    result

    expect(WebMock).to have_requested(:post, calculations_url).with { |req| JSON.parse(req.body)["transaction"]["id"].nil? }
    expect(IntegrationResource.where(syncable: invoice)).to be_empty
  end

  context "when finalized" do
    let(:finalized) { true }

    it "sends the invoice id as transaction id" do
      result

      expect(WebMock).to have_requested(:post, calculations_url)
        .with { |req| JSON.parse(req.body)["transaction"]["id"] == invoice.id }
    end

    it "stores the calculation id" do
      expect(result).to be_success
      expect(IntegrationResource.where(syncable: invoice).sole).to have_attributes(
        organization_id: organization.id, integration:, external_id: "calc_1", resource_type: "invoice"
      )
    end

    context "when a calculation is already stored" do
      before do
        create(:integration_resource, organization:, integration:, syncable: invoice, resource_type: :invoice, external_id: "calc_0")
      end

      it "replaces it" do
        expect { result }.not_to change(IntegrationResource, :count)
        expect(IntegrationResource.where(syncable: invoice).sole.external_id).to eq("calc_1")
      end
    end

    context "when Fonoa answers without a calculation id" do
      let(:calculation_response) { {data: {result: {total_net:, total_taxes:, items:}}}.to_json }

      it "fails with calculation_id_missing" do
        expect(result).not_to be_success
        expect(result.error.code).to eq("calculation_id_missing")
      end
    end
  end

  context "when not finalized and Fonoa answers without a calculation id" do
    let(:calculation_response) { {data: {result: {total_net:, total_taxes:, items:}}}.to_json }

    it "returns the taxes" do
      expect(result).to be_success
      expect(result.calculation_id).to be_nil
    end
  end

  context "when there is no fee" do
    let(:fees) { [] }

    it "returns no fee and sends nothing" do
      expect(result).to be_success
      expect(result.fees).to eq([])
      expect(result.calculation_id).to be_nil
      expect(WebMock).not_to have_requested(:post, calculations_url)
    end
  end

  context "when no fee has an amount" do
    let(:subtotal_cents) { 0 }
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

  context "when the lines do not add up to the invoice subtotal" do
    let(:subtotal_cents) { 14_000 }

    it "fails without calling Fonoa" do
      expect(result).not_to be_success
      expect(result.error.code).to eq("amount_mismatch")
      expect(result.error.error_message).to eq("Fonoa lines do not add up to the invoice subtotal")
      expect(WebMock).not_to have_requested(:post, calculations_url)
    end
  end

  context "when Fonoa answers a net total that differs from the lines" do
    let(:total_net) { "149.99" }

    it "fails with amount_mismatch" do
      expect(result).not_to be_success
      expect(result.error.code).to eq("amount_mismatch")
    end
  end

  context "when the currency has no decimals and the tax is fractional" do
    let(:currency) { "JPY" }
    let(:subtotal_cents) { 150 }
    let(:fee_amounts) { [100, 50] }
    let(:total_net) { "150" }
    let(:items) do
      [
        {id: line_ids[0], indirect_tax_amount: "10.5", tax_breakdown: [{name: "VAT", rate: "0.1", amount: "10.5", type: "vat"}]},
        {id: line_ids[1], indirect_tax_amount: "5", tax_breakdown: [{name: "VAT", rate: "0.1", amount: "5", type: "vat"}]}
      ]
    end

    it "fails with amount_mismatch" do
      expect(result).not_to be_success
      expect(result.error.code).to eq("amount_mismatch")
    end
  end

  context "when the fees have no tax category" do
    before { IntegrationCollectionMappings::FonoaCollectionMapping.where(integration:).delete_all }

    it "fails with tax_category_code_missing" do
      expect(result).not_to be_success
      expect(result.error.code).to eq("tax_category_code_missing")
      expect(WebMock).not_to have_requested(:post, calculations_url)
    end
  end

  context "when Fonoa answers 400" do
    before { stub_request(:post, calculations_url).to_return(status: 400, body: {message: "bad"}.to_json) }

    it "fails with validation" do
      expect(result).not_to be_success
      expect(result.error.code).to eq("validation")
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

    it "raises a transient error" do
      expect { result }.to raise_error(Integrations::Fonoa::TransientError)
    end
  end
end
