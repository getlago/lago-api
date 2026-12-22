# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Whop::Webhooks::RefundEventService do
  subject(:result) { described_class.call(payment_provider: whop_provider, event:) }

  let(:whop_provider) { create(:whop_provider) }
  let(:event) { {"type" => "refund.updated", "data" => {"id" => "rf_Lago1234567890", "status" => "pending"}} }
  let(:whop_refund) do
    JSON.parse(File.read("spec/fixtures/whop/refund.json"))
      .merge("status" => "succeeded", "metadata" => {"lago_payment_provider_id" => lago_payment_provider_id})
  end
  let(:lago_payment_provider_id) { whop_provider.id }
  let(:refund_service) { instance_double(CreditNotes::Refunds::WhopService) }

  before do
    stub_request(:get, "https://api.whop.com/api/v1/refunds/rf_Lago1234567890").to_return(status: 200, body: whop_refund.to_json)
    allow(CreditNotes::Refunds::WhopService).to receive(:new).and_return(refund_service)
    allow(refund_service).to receive(:update_status).and_return(BaseService::Result.new)
  end

  it "applies the refund as the Whop API states it" do
    expect(result).to be_success
    expect(refund_service).to have_received(:update_status).with(payment_provider: whop_provider, whop_refund:)
  end

  context "when another Lago connection asked for the refund" do
    let(:lago_payment_provider_id) { SecureRandom.uuid }

    it "ignores it" do
      expect(result).to be_success
      expect(refund_service).not_to have_received(:update_status)
    end
  end
end
