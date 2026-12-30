# frozen_string_literal: true

RSpec.shared_context "with contract wallet transaction webhooks" do
  let(:feature_flags) { %w[product_catalog catalog_wallets] }
  let(:organization) { create(:organization, feature_flags:, webhook_url: nil) }
  let(:customer) { create(:customer, organization:, external_id: "customer-1", currency: "USD") }
  let(:contract) { create(:contract, organization:, customer:, external_id: "contract-1", code: "pro") }
  let(:wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "credits") }
  let(:event_types) { nil }
  let(:endpoint) { create(:webhook_endpoint, organization:, event_types:) }

  before { endpoint }

  def top_up_body(entry)
    {
      "lago_id" => entry.id,
      "external_id" => "top-up-1",
      "lago_wallet_id" => wallet.id,
      "wallet_code" => "credits",
      "lago_contract_id" => contract.id,
      "external_contract_id" => "contract-1",
      "contract_code" => "pro",
      "external_customer_id" => "customer-1",
      "lago_invoice_id" => nil,
      "purchase_order_number" => nil,
      "lago_credit_allocation_id" => nil,
      "credit_allocation_code" => nil,
      "direction" => "inbound",
      "status" => "pending",
      "reason" => "top_up",
      "allocation_type" => nil,
      "currency" => "USD",
      "purchase_amount_cents" => 5000,
      "invoice_requires_successful_payment" => true,
      "credit_amount_cents" => 10_000,
      "credit_amount" => "100.00",
      "remaining_credit_amount_cents" => 0,
      "remaining_credit_amount" => "0.00",
      "priority" => 10,
      "settled_at" => nil,
      "failed_at" => nil,
      "created_at" => entry.created_at.iso8601,
      "updated_at" => entry.updated_at.iso8601,
      "metadata" => nil
    }
  end

  def webhook_payload(type, body)
    {
      "webhook_type" => type,
      "object_type" => "contract_wallet_transaction",
      "organization_id" => organization.id,
      "contract_wallet_transaction" => body
    }
  end
end
