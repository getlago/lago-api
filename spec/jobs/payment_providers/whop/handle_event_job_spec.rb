# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Whop::HandleEventJob do
  subject(:perform) { described_class.perform_now(payment_provider: whop_provider, event:) }

  let(:whop_provider) { create(:whop_provider) }
  let(:event) { {type: "refund.updated", data: {id: "rf_Lago1234567890"}}.to_json }

  context "when a refund event arrives before the refund is recorded" do
    let(:whop_refund) do
      JSON.parse(File.read("spec/fixtures/whop/refund.json")).merge(
        "status" => "succeeded",
        "metadata" => {"lago_payment_provider_id" => whop_provider.id, "lago_credit_note_id" => credit_note.id}
      )
    end
    let(:credit_note) { create(:credit_note, refund_status: :pending) }

    before do
      stub_request(:get, "https://api.whop.com/api/v1/refunds/rf_Lago1234567890").to_return(status: 200, body: whop_refund.to_json)
    end

    it "retries the event, which applies once the refund exists" do
      expect { perform }.to have_enqueued_job(described_class).with(payment_provider: whop_provider, event:)

      create(:refund, credit_note:, payment_provider: whop_provider, provider_refund_id: "rf_Lago1234567890", status: "pending")
      described_class.perform_now(payment_provider: whop_provider, event:)

      expect(credit_note.reload).to be_succeeded
    end
  end
end
