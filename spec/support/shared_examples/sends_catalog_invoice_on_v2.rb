# frozen_string_literal: true

RSpec.shared_examples "sends the catalog invoice on v2" do
  it "keeps the v1 payload for a legacy invoice" do
    webhook_service.call

    payload = Webhook.order(created_at: :desc).first.payload["invoice"]
    expect(payload).to include("lago_id" => invoice.id)
    expect(payload).to have_key("self_billed")
    expect(payload).not_to have_key("contracts")
  end

  context "with a catalog invoice" do
    let(:catalog_invoice) do
      create(:invoice, organization:, customer:, invoice_type: :contract,
        prepaid_credit_before_tax_amount_cents: 100, prepaid_credit_after_tax_amount_cents: 200)
    end

    it "sends the v2 payload" do
      described_class.new(object: catalog_invoice).call

      payload = Webhook.order(created_at: :desc).first.payload["invoice"]
      expect(payload).to include(
        "lago_id" => catalog_invoice.id,
        "invoice_type" => "contract",
        "applied_taxes" => [],
        "wallet_credits_before_tax_amount_cents" => 100,
        "wallet_credits_after_tax_amount_cents" => 200,
        "contracts" => [],
        "applied_invoice_custom_sections" => [],
        "error_details" => []
      )
      expect(payload).not_to include("wallet_credit_before_tax_amount_cents", "wallet_credit_after_tax_amount_cents")
      expect(payload).not_to include("fees", "customer")
      expect(payload).not_to have_key("subscriptions")
      expect(payload).not_to have_key("self_billed")
    end
  end
end
