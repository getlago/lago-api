# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Aggregator::TaxCodesService do
  subject(:tax_codes_service) { described_class.new(integration:) }

  before_all do
    create_default(:organization)
  end

  let(:integration) { create(:quickbooks_integration) }

  describe ".call" do
    let(:lago_client) { instance_double(LagoHttpClient::Client) }
    let(:records_endpoint) { "https://api.nango.dev/records" }
    let(:params) { {model: "TaxCode", limit: 450} }

    let(:headers) do
      {
        "Connection-Id" => "quickbooks-test-connection",
        "Authorization" => "Bearer #{ENV["NANGO_SECRET_KEY"]}",
        "Provider-Config-Key" => "quickbooks"
      }
    end

    let(:aggregator_response) do
      path = Rails.root.join("spec/fixtures/integration_aggregator/quickbooks_tax_codes_response.json")
      JSON.parse(File.read(path))
    end

    before do
      allow(LagoHttpClient::Client).to receive(:new)
        .with(records_endpoint, retries_on: [OpenSSL::SSL::SSLError])
        .and_return(lago_client)
      allow(lago_client).to receive(:get)
        .with(headers:, params:)
        .and_return(aggregator_response)
    end

    it "stores the active tax code records with their id, name and rate" do
      result = tax_codes_service.call

      expect(lago_client).to have_received(:get).with(headers:, params:).once
      expect(result.tax_codes.map { |tax_code| [tax_code.external_id, tax_code.external_name, tax_code.tax_rate] })
        .to eq(
          [
            ["10", "Lago Tax", BigDecimal("0")],
            ["11", "Zero Rated", BigDecimal("0")],
            ["12", "NY City", BigDecimal("8.375")],
            ["13", "TAX", nil],
            ["14", "Broken Rate", nil]
          ]
        )
      expect(integration.integration_items.pluck(:item_type).uniq).to eq(["tax"])
      expect(integration.integration_items.find_by(external_id: "12").tax_rate).to be_a(BigDecimal)
    end

    it "skips inactive and deleted records" do
      tax_codes_service.call

      expect(integration.integration_items.pluck(:external_id)).not_to include("15", "16")
    end

    context "with numeric or blank rates" do
      let(:aggregator_response) do
        record = super()["records"].first
        {
          "records" => [
            record.merge("id" => "20", "total_rate" => 0),
            record.merge("id" => "21", "total_rate" => 7.5),
            record.merge("id" => "22", "total_rate" => ""),
            record.merge("id" => "23", "total_rate" => "-1.25"),
            record.merge("id" => "24", "total_rate" => "1."),
            record.merge("id" => "25", "total_rate" => "1e2")
          ],
          "next_cursor" => nil
        }
      end

      it "stores a decimal rate as is and nil for anything else" do
        result = tax_codes_service.call

        expect(result.tax_codes.map { |tax_code| [tax_code.external_id, tax_code.tax_rate] }).to eq(
          [
            ["20", BigDecimal("0")],
            ["21", BigDecimal("7.5")],
            ["22", nil],
            ["23", BigDecimal("-1.25")],
            ["24", nil],
            ["25", nil]
          ]
        )
      end
    end

    context "with duplicate ids across pages" do
      let(:second_page) do
        {
          "records" => [aggregator_response["records"].first.merge("name" => "Lago Tax Again")],
          "next_cursor" => nil
        }
      end

      before do
        allow(lago_client).to receive(:get)
          .with(headers:, params:)
          .and_return(aggregator_response.merge("next_cursor" => "cursor-abc"))
        allow(lago_client).to receive(:get)
          .with(headers:, params: params.merge(cursor: "cursor-abc"))
          .and_return(second_page)
      end

      it "stores each id once" do
        result = tax_codes_service.call

        expect(result.tax_codes.map(&:external_id)).to eq(%w[10 11 12 13 14])
        expect(integration.integration_items.where(external_id: "10").pluck(:external_name)).to eq(["Lago Tax"])
      end
    end

    context "with no available record" do
      before do
        allow(lago_client).to receive(:get)
          .with(headers:, params:)
          .and_return({"records" => [], "next_cursor" => nil})
        create(:integration_item, integration:, item_type: :tax, external_id: "1")
      end

      it "removes the existing tax codes and returns none" do
        result = tax_codes_service.call

        expect(result).to be_success
        expect(result.tax_codes).to be_empty
        expect(integration.integration_items.tax).to be_empty
      end
    end

    context "with existing integration items" do
      let(:other_integration) { create(:quickbooks_integration, organization: create(:organization)) }
      let!(:old_tax_code) { create(:integration_item, integration:, item_type: :tax, external_id: "1") }
      let!(:standard_item) { create(:integration_item, integration:, item_type: :standard, external_id: "2") }
      let!(:account_item) { create(:integration_item, integration:, item_type: :account, external_id: "3") }
      let!(:customer_item) { create(:integration_item, integration:, item_type: :customer, external_id: "4") }
      let!(:other_tax_code) { create(:integration_item, integration: other_integration, item_type: :tax, external_id: "5") }

      it "replaces only the tax codes of the integration" do
        tax_codes_service.call

        expect(IntegrationItem.exists?(old_tax_code.id)).to be(false)
        expect(integration.integration_items.tax.pluck(:external_id)).to contain_exactly("10", "11", "12", "13", "14")
        expect(integration.integration_items.where.not(item_type: :tax))
          .to contain_exactly(standard_item, account_item, customer_item)
        expect(other_tax_code.reload.external_id).to eq("5")
      end
    end

    context "with an integration on another organization" do
      let(:integration) { create(:quickbooks_integration, organization: create(:organization)) }

      it "stores the tax codes on the organization of the integration" do
        tax_codes_service.call

        expect(integration.integration_items.tax.pluck(:organization_id).uniq).to eq([integration.organization_id])
      end
    end

    context "with an existing tax code" do
      let!(:old_tax_code) { create(:integration_item, integration:, item_type: :tax, external_id: "1") }

      it "locks the integration before deleting the tax codes" do
        tax_codes_at_lock = nil
        allow(integration).to receive(:lock!).and_wrap_original do |original|
          tax_codes_at_lock = integration.integration_items.tax.pluck(:id)
          original.call
        end

        tax_codes_service.call

        expect(integration).to have_received(:lock!).once
        expect(tax_codes_at_lock).to eq([old_tax_code.id])
        expect(IntegrationItem.exists?(old_tax_code.id)).to be(false)
      end
    end

    context "when inserting the tax codes fails" do
      let!(:old_tax_code) { create(:integration_item, integration:, item_type: :tax, external_id: "1") }

      before do
        allow(IntegrationItem).to receive(:insert_all!).and_raise(ActiveRecord::StatementInvalid, "insert failed")
      end

      it "raises and keeps the existing tax codes" do
        expect { tax_codes_service.call }.to raise_error(ActiveRecord::StatementInvalid, "insert failed")

        expect(integration.integration_items.tax.pluck(:id)).to eq([old_tax_code.id])
      end
    end

    context "when the response has a next cursor" do
      let(:second_page) do
        {
          "records" => [aggregator_response["records"].first.merge("id" => "30", "name" => "Page Two")],
          "next_cursor" => nil
        }
      end

      before do
        allow(lago_client).to receive(:get)
          .with(headers:, params:)
          .and_return(aggregator_response.merge("next_cursor" => "cursor-abc"))
        allow(lago_client).to receive(:get)
          .with(headers:, params: params.merge(cursor: "cursor-abc"))
          .and_return(second_page)
      end

      it "fetches the next pages until the cursor is blank" do
        result = tax_codes_service.call

        expect(lago_client).to have_received(:get).twice
        expect(result.tax_codes.map(&:external_id)).to eq(%w[10 11 12 13 14 30])
      end
    end

    context "when every response has a next cursor" do
      let!(:old_tax_code) { create(:integration_item, integration:, item_type: :tax, external_id: "1") }

      before do
        allow(Rails.logger).to receive(:warn)
        allow(lago_client).to receive(:get)
          .with(headers: anything, params: anything)
          .and_return(aggregator_response.merge("next_cursor" => "c"))
      end

      it "stops at the request limit, fails and keeps the existing tax codes" do
        result = tax_codes_service.call

        expect(lago_client).to have_received(:get).exactly(25).times
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages).to eq(tax_codes: ["too_many_tax_codes"])
        expect(integration.integration_items.tax.pluck(:id)).to eq([old_tax_code.id])
        expect(Rails.logger).to have_received(:warn)
          .with(%(QuickBooks tax codes over the fetch limit {"integration_id":"#{integration.id}","fetched":125}))
      end
    end

    context "when fetching a subsequent page fails" do
      let!(:old_tax_code) { create(:integration_item, integration:, item_type: :tax, external_id: "1") }

      before do
        allow(lago_client).to receive(:get)
          .with(headers:, params:)
          .and_return(aggregator_response.merge("next_cursor" => "cursor-abc"))
        allow(lago_client).to receive(:get)
          .with(headers:, params: params.merge(cursor: "cursor-abc"))
          .and_raise(StandardError, "aggregator unavailable")
      end

      it "raises and keeps the existing tax codes" do
        expect { tax_codes_service.call }.to raise_error(StandardError, "aggregator unavailable")

        expect(integration.integration_items.tax.pluck(:id)).to eq([old_tax_code.id])
      end
    end
  end

  describe "#fetch_records" do
    subject(:method_call) { tax_codes_service.send(:fetch_records, limit: described_class::LIMIT, cursor: "next_cursor_value") }

    let(:lago_client) { instance_double(LagoHttpClient::Client, get: {}) }

    before { allow(LagoHttpClient::Client).to receive(:new).and_return(lago_client) }

    it "requests the TaxCode records" do
      method_call

      expect(lago_client).to have_received(:get)
        .with(headers: anything, params: {model: "TaxCode", limit: described_class::LIMIT, cursor: "next_cursor_value"})
    end
  end
end
