# frozen_string_literal: true

require "rails_helper"

RSpec.describe Fees::ApplyProviderTaxesToStandaloneFeesService do
  subject(:service) { described_class.new(customer:, fees:, currency: "EUR") }

  let_it_be(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:integration) { create(:anrok_integration, organization:) }
  let(:integration_customer) { create(:anrok_customer, integration:, customer:) }

  let(:fee1) { create(:fee, amount_cents: 1000, precise_amount_cents: 1000, taxes_amount_cents: 0, taxes_precise_amount_cents: 0) }
  let(:fee2) { create(:fee, amount_cents: 500, precise_amount_cents: 500, taxes_amount_cents: 0, taxes_precise_amount_cents: 0) }
  let(:fees) { [fee1, fee2] }

  let(:response) { instance_double(Net::HTTPOK) }
  let(:lago_client) { instance_double(LagoHttpClient::Client) }
  let(:endpoint) { "https://api.nango.dev/action/trigger" }

  let(:integration_collection_mapping) do
    create(
      :netsuite_collection_mapping,
      integration:,
      mapping_type: :fallback_item,
      settings: {external_id: "1", external_account_code: "11", external_name: ""}
    )
  end

  before do
    integration_collection_mapping
    integration_customer

    allow(LagoHttpClient::Client).to receive(:new)
      .with(endpoint, retries_on: [OpenSSL::SSL::SSLError])
      .and_return(lago_client)
  end

  describe "#call" do
    context "when provider returns taxes successfully" do
      let(:body) do
        {
          succeededInvoices: [{
            id: "inv_123",
            fees: [
              {item_id: fee1.id, item_code: "code_1", amount_cents: 1000, tax_amount_cents: 100,
               tax_breakdown: [{name: "VAT", rate: "0.10", tax_amount: 100, type: "tax"}]},
              {item_id: fee2.id, item_code: "code_2", amount_cents: 500, tax_amount_cents: 50,
               tax_breakdown: [{name: "VAT", rate: "0.10", tax_amount: 50, type: "tax"}]}
            ]
          }],
          failedInvoices: []
        }.to_json
      end

      before do
        allow(lago_client).to receive(:post_with_response).and_return(response)
        allow(response).to receive(:body).and_return(body)
      end

      it "calls the finalized tax action" do
        service.call

        expect(lago_client).to have_received(:post_with_response)
          .with(hash_including(action_name: "anrok-create-or-update-transaction"), anything)
      end

      it "applies provider taxes to each fee" do
        result = service.call

        expect(result).to be_success

        expect(fee1.applied_taxes.count).to eq(1)
        expect(fee1.applied_taxes.first.tax_name).to eq("VAT")
        expect(fee1.taxes_amount_cents).to eq(100)

        expect(fee2.applied_taxes.count).to eq(1)
        expect(fee2.applied_taxes.first.tax_name).to eq("VAT")
        expect(fee2.taxes_amount_cents).to eq(50)
      end
    end

    context "when a charge is split over several fees that are not persisted" do
      let(:billable_metric) { create(:billable_metric, organization:) }
      let(:plan) { create(:plan, organization:) }
      let(:charge) { create(:standard_charge, organization:, plan:, billable_metric:) }
      let(:charge_id) { charge.id }

      let(:fee1) do
        build(:charge_fee, organization:, charge:, amount_cents: 1000, precise_amount_cents: 1000, taxes_amount_cents: 0, taxes_precise_amount_cents: 0)
      end
      let(:fee2) do
        build(:charge_fee, organization:, charge:, amount_cents: 500, precise_amount_cents: 500, taxes_amount_cents: 0, taxes_precise_amount_cents: 0)
      end

      let(:body) do
        {
          succeededInvoices: [{
            id: "inv_123",
            fees: [
              {item_key: charge_id, item_id: charge_id, item_code: "code_1", amount_cents: 1500,
               tax_amount_cents: 150, tax_breakdown: [{name: "VAT", rate: "0.10", tax_amount: 150, type: "tax"}]}
            ]
          }],
          failedInvoices: []
        }.to_json
      end

      before do
        allow(lago_client).to receive(:post_with_response).and_return(response)
        allow(response).to receive(:body).and_return(body)
      end

      it "splits the group taxes over the fees" do
        result = service.call

        expect(result).to be_success
        expect(fee1.taxes_amount_cents).to eq(100)
        expect(fee2.taxes_amount_cents).to eq(50)
        expect(fees.sum(&:taxes_amount_cents)).to eq(150)
      end
    end

    context "when provider refuses the fees" do
      let(:body) do
        {
          succeededInvoices: [],
          failedInvoices: [{validation_errors: {type: "customerAddressCouldNotResolve"}}]
        }.to_json
      end

      before do
        allow(lago_client).to receive(:post_with_response).and_return(response)
        allow(response).to receive(:body).and_return(body)
      end

      it "returns success without applying taxes" do
        result = service.call

        expect(result).to be_success
        expect(fee1.applied_taxes).to be_empty
        expect(fee1.taxes_amount_cents).to eq(0)
        expect(fee2.applied_taxes).to be_empty
        expect(fee2.taxes_amount_cents).to eq(0)
      end

      it "sends the tax provider error webhook" do
        expect { service.call }.to have_enqueued_job(SendWebhookJob).exactly(:once).with(
          "customer.tax_provider_error",
          customer,
          provider: "anrok",
          provider_code: integration.code,
          provider_error: {
            message: "Service failure",
            error_code: "customerAddressCouldNotResolve"
          }
        )
      end
    end

    context "when estimating the fees" do
      subject(:service) { described_class.new(customer:, fees:, currency: "EUR", estimate: true) }

      before do
        allow(lago_client).to receive(:post_with_response).and_return(response)
        allow(response).to receive(:body).and_return(body)
      end

      context "when provider returns taxes successfully" do
        let(:body) do
          {
            succeededInvoices: [{
              id: "inv_123",
              fees: [
                {item_id: fee1.id, item_code: "code_1", amount_cents: 1000, tax_amount_cents: 100,
                 tax_breakdown: [{name: "VAT", rate: "0.10", tax_amount: 100, type: "tax"}]},
                {item_id: fee2.id, item_code: "code_2", amount_cents: 500, tax_amount_cents: 50,
                 tax_breakdown: [{name: "VAT", rate: "0.10", tax_amount: 50, type: "tax"}]}
              ]
            }],
            failedInvoices: []
          }.to_json
        end

        it "applies the taxes of the draft tax action" do
          result = service.call

          expect(result).to be_success
          expect(lago_client).to have_received(:post_with_response)
            .with(hash_including(action_name: "anrok-create-ephemeral-transaction"), anything).once
          expect(lago_client).not_to have_received(:post_with_response)
            .with(hash_including(action_name: "anrok-create-or-update-transaction"), anything)
          expect(fee1.taxes_amount_cents).to eq(100)
          expect(fee2.taxes_amount_cents).to eq(50)
        end
      end

      context "when provider refuses the fees" do
        let(:body) do
          {
            succeededInvoices: [],
            failedInvoices: [{validation_errors: {type: "customerAddressCouldNotResolve"}}]
          }.to_json
        end

        it "returns success without applying taxes and sends the tax provider error webhook" do
          result = nil
          expect { result = service.call }.to have_enqueued_job(SendWebhookJob).exactly(:once).with(
            "customer.tax_provider_error",
            customer,
            provider: "anrok",
            provider_code: integration.code,
            provider_error: {
              message: "Service failure",
              error_code: "customerAddressCouldNotResolve"
            }
          )

          expect(result).to be_success
          expect(fee1.applied_taxes).to be_empty
          expect(fee2.applied_taxes).to be_empty
        end
      end

      context "when provider returns a server error" do
        let(:body) { nil }

        before do
          allow(lago_client).to receive(:post_with_response)
            .and_raise(LagoHttpClient::HttpError.new(500, "error", "http://test"))
        end

        it "raises the server error" do
          expect { service.call }.to raise_error(Integrations::Aggregator::ServerError)
        end
      end

      context "when provider returns a client error" do
        let(:body) { nil }

        before do
          allow(lago_client).to receive(:post_with_response)
            .and_raise(LagoHttpClient::HttpError.new(422, "error", "http://test"))
        end

        it "returns success without applying taxes" do
          expect(service.call).to be_success
          expect(fee1.applied_taxes).to be_empty
          expect(fee2.applied_taxes).to be_empty
        end
      end

      context "with the draft taxes cache", cache: :memory do
        let(:body) do
          {
            succeededInvoices: [{
              id: "inv_123",
              fees: [
                {item_id: fee1.id, item_code: "code_1", amount_cents: 1000, tax_amount_cents: 100,
                 tax_breakdown: [{name: "VAT", rate: "0.10", tax_amount: 100, type: "tax"}]},
                {item_id: fee2.id, item_code: "code_2", amount_cents: 500, tax_amount_cents: 50,
                 tax_breakdown: [{name: "VAT", rate: "0.10", tax_amount: 50, type: "tax"}]}
              ]
            }],
            failedInvoices: []
          }.to_json
        end

        it "asks the provider once for identical estimates" do
          described_class.call(customer:, fees:, currency: "EUR", estimate: true)
          service.call

          expect(lago_client).to have_received(:post_with_response).once
        end

        context "when the rates cache is on" do
          before { stub_const("ENV", ENV.to_h.merge("LAGO_DRAFT_TAX_RATES_CACHE_TTL_SECONDS" => "3600")) }

          it "asks the provider again for other amounts" do
            described_class.call(customer:, fees:, currency: "EUR", estimate: true)
            fee1.update!(amount_cents: 1100, precise_amount_cents: 1100)
            service.call

            expect(lago_client).to have_received(:post_with_response).twice
          end
        end
      end
    end

    context "when provider returns a failure" do
      before do
        allow(lago_client).to receive(:post_with_response)
          .and_raise(LagoHttpClient::HttpError.new(500, "error", "http://test"))
      end

      it "returns success without applying taxes" do
        result = service.call

        expect(result).to be_success

        expect(fee1.applied_taxes).to be_empty
        expect(fee1.taxes_amount_cents).to eq(0)

        expect(fee2.applied_taxes).to be_empty
        expect(fee2.taxes_amount_cents).to eq(0)
      end
    end
  end
end
