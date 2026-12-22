# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Fonoa::Taxes::RecordCommitFailureService do
  subject(:result) { described_class.call(invoice:, message: "Fonoa refused the API key", error_code:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:invoice) { create(:invoice, :finalized, organization:, customer:) }
  let(:integration) { create(:fonoa_integration, organization:) }
  let(:error_code) { "invalid_api_key" }

  before do
    create(:integration_resource, integration:, organization:, syncable: invoice, resource_type: :invoice, external_id: "calc_1")
  end

  it "records a commit_failed tax error and sends the provider error webhook" do
    expect(result).to be_success
    expect(invoice.error_details.tax_error.sole.details)
      .to eq("tax_error" => "commit_failed", "tax_error_message" => "Fonoa refused the API key")
    expect(SendWebhookJob).to have_been_enqueued.with(
      "customer.tax_provider_error",
      customer,
      provider: "fonoa",
      provider_code: integration.code,
      provider_error: {message: "Fonoa refused the API key", error_code: "invalid_api_key"}
    )
  end

  context "without a Fonoa error code" do
    let(:error_code) { nil }

    it "sends commit_failed as the error code" do
      result

      expect(SendWebhookJob).to have_been_enqueued.with(
        "customer.tax_provider_error",
        customer,
        provider: "fonoa",
        provider_code: integration.code,
        provider_error: {message: "Fonoa refused the API key", error_code: "commit_failed"}
      )
    end
  end
end
