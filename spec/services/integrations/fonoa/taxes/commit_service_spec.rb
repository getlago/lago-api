# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Fonoa::Taxes::CommitService do
  subject(:result) { described_class.call(invoice:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:integration) { create(:fonoa_integration, organization:) }
  let(:invoice) { create(:invoice, :finalized, organization:, customer:) }
  let(:calculation_id) { "calc_1" }
  let(:calculation_url) { "https://api-demo.fonoa.com/tax/v2/calculations/#{calculation_id}" }

  def calculation_body(status)
    {data: {id: calculation_id, status:}}.to_json
  end

  before do
    create(:fonoa_customer, integration:, customer:)
    create(:integration_resource, integration:, organization:, syncable: invoice, resource_type: :invoice, external_id: calculation_id)
  end

  def commit_failed_errors
    invoice.error_details.tax_error.select { it.details["tax_error"] == "commit_failed" }
  end

  context "when Fonoa already committed the calculation" do
    before do
      stub_request(:get, calculation_url).to_return(status: 200, body: calculation_body("commited"))
    end

    it "does not send a commit" do
      expect(result).to be_success
      expect(WebMock).not_to have_requested(:post, "#{calculation_url}/commit")
    end

    it "clears a commit_failed tax error and keeps the others" do
      create(:error_detail, owner: invoice, organization:, error_code: :tax_error, details: {tax_error: "commit_failed"})
      other = create(:error_detail, owner: invoice, organization:, error_code: :tax_error, details: {tax_error: "validation"})

      result

      expect(invoice.error_details.tax_error.to_a).to eq([other])
    end
  end

  context "when the calculation is committed by the call" do
    before do
      stub_request(:get, calculation_url).to_return(
        {status: 200, body: calculation_body("calculated")},
        {status: 200, body: calculation_body("commited")}
      )
      stub_request(:post, "#{calculation_url}/commit").to_return(status: 202, body: "")
    end

    it "posts the commit with the current time, then reads the calculation again" do
      freeze_time do
        expect(result).to be_success

        expect(WebMock).to have_requested(:post, "#{calculation_url}/commit")
          .with { |req| JSON.parse(req.body)["timestamp"] == Time.current.utc.strftime("%Y-%m-%dT%H:%M:%S%:z") }.once
        expect(WebMock).to have_requested(:get, calculation_url).twice
      end
    end

    it "clears a commit_failed tax error and keeps the others" do
      create(:error_detail, owner: invoice, organization:, error_code: :tax_error, details: {tax_error: "commit_failed"})
      other = create(:error_detail, owner: invoice, organization:, error_code: :tax_error, details: {tax_error: "validation"})

      result

      expect(invoice.error_details.tax_error.to_a).to eq([other])
    end

    it "commits the calculation under the invoice lock" do
      lock_held = []
      stub_request(:post, "#{calculation_url}/commit").to_return do |_request|
        lock_held << ActiveRecord::Base.advisory_lock_exists?("fonoa-invoice-#{invoice.id}")
        {status: 202, body: ""}
      end

      result

      expect(lock_held).to eq([true])
    end

    context "when the customer is no longer linked to Fonoa" do
      before { customer.fonoa_customer.destroy! }

      it "commits the stored calculation" do
        expect(result).to be_success
        expect(WebMock).to have_requested(:post, "#{calculation_url}/commit")
      end
    end
  end

  context "when Fonoa still answers calculated after the commit" do
    before do
      stub_request(:get, calculation_url).to_return(status: 200, body: calculation_body("calculated"))
      stub_request(:post, "#{calculation_url}/commit").to_return(status: 202, body: "")
    end

    it "raises CommitPendingError" do
      expect { result }.to raise_error(Integrations::Fonoa::Taxes::CommitPendingError)
    end
  end

  context "when the calculation is not found" do
    before { stub_request(:get, calculation_url).to_return(status: 404, body: "") }

    it "records a commit_failed tax error" do
      expect(result).to be_success
      expect(commit_failed_errors.map(&:details)).to eq([
        {"tax_error" => "commit_failed", "tax_error_message" => "Fonoa has no calculation with this id"}
      ])
      expect(WebMock).not_to have_requested(:post, "#{calculation_url}/commit")
    end
  end

  context "when the calculation is not found after an accepted commit" do
    before do
      stub_request(:get, calculation_url).to_return(
        {status: 200, body: calculation_body("calculated")},
        {status: 404, body: ""}
      )
      stub_request(:post, "#{calculation_url}/commit").to_return(status: 202, body: "")
    end

    it "records a commit_failed tax error" do
      expect(result).to be_success
      expect(commit_failed_errors.map(&:details)).to eq([
        {"tax_error" => "commit_failed", "tax_error_message" => "Fonoa has no calculation with this id"}
      ])
      expect(WebMock).to have_requested(:get, calculation_url).twice
    end
  end

  context "when Fonoa refuses the commit" do
    before do
      stub_request(:get, calculation_url).to_return(status: 200, body: calculation_body("calculated"))
      stub_request(:post, "#{calculation_url}/commit").to_return(status: 401, body: "")
    end

    it "records a commit_failed tax error" do
      expect(result).to be_success
      expect(commit_failed_errors.size).to eq(1)
      expect(commit_failed_errors.first.details["tax_error_message"]).to eq("Fonoa refused the API key")
    end

    it "sends the provider error webhook" do
      result

      expect(SendWebhookJob).to have_been_enqueued.with(
        "customer.tax_provider_error",
        customer,
        provider: "fonoa",
        provider_code: integration.code,
        provider_error: {message: "Fonoa refused the API key", error_code: "invalid_api_key"}
      )
    end
  end

  context "when Fonoa is unavailable" do
    before { stub_request(:get, calculation_url).to_return(status: 503, body: "") }

    it "raises TransientError" do
      expect { result }.to raise_error(Integrations::Fonoa::TransientError)
    end
  end

  context "when the invoice is not finalized" do
    let(:invoice) { create(:invoice, :voided, organization:, customer:) }

    it "sends no request" do
      expect(result).to be_success
      expect(WebMock).not_to have_requested(:any, /fonoa/)
    end
  end

  context "when the invoice is voided while the job waits for the lock" do
    before do
      invoice
      Invoice.where(id: invoice.id).update_all(status: :voided) # rubocop:disable Rails/SkipsModelValidations
    end

    it "sends no request" do
      expect(invoice).to be_finalized
      expect(result).to be_success
      expect(WebMock).not_to have_requested(:any, /fonoa/)
    end
  end

  context "when an accounting integration stored its invoice id before the Fonoa calculation" do
    let(:netsuite_integration) { create(:netsuite_integration, organization:) }

    before do
      create(:integration_resource, integration: netsuite_integration, organization:, syncable: invoice, resource_type: :invoice, external_id: "ns_1", created_at: 1.day.ago)
      stub_request(:get, calculation_url).to_return(status: 200, body: calculation_body("commited"))
    end

    it "reads the Fonoa calculation" do
      expect(result).to be_success
      expect(WebMock).to have_requested(:get, calculation_url).once
    end
  end

  context "when the invoice has no stored calculation" do
    before { IntegrationResource.delete_all }

    it "sends no request" do
      expect(result).to be_success
      expect(WebMock).not_to have_requested(:any, /fonoa/)
    end
  end
end
