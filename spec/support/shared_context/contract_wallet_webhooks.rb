# frozen_string_literal: true

RSpec.shared_context "with contract wallet webhooks" do
  let(:feature_flags) { %w[product_catalog catalog_wallets] }
  let(:organization) { create(:organization, feature_flags:, webhook_url: nil) }
  let(:customer) { create(:customer, organization:, external_id: "customer-1", currency: "USD") }
  let(:contract) { create(:contract, organization:, customer:, external_id: "contract-1", code: "pro") }
  let(:tax) { create(:tax, organization:, code: "vat", name: "VAT", rate: 20, description: nil) }
  let(:endpoint) { create(:webhook_endpoint, organization:, event_types:) }
  let(:settings) do
    {
      name: "Credits", priority: 10, tax_codes: [tax.code],
      scope: [{type: "contract", fee_types: ["metered"]}], metadata: {"_aj_globalid" => "team-1"}
    }
  end

  before { endpoint }

  def wallet_payload(type, wallet)
    precision = (type == "contract_wallet.updated") ? 6 : 0

    {
      "webhook_type" => type,
      "object_type" => "contract_wallet",
      "organization_id" => organization.id,
      "contract_wallet" => {
        "lago_id" => wallet.id,
        "lago_contract_id" => contract.id,
        "external_contract_id" => "contract-1",
        "contract_code" => "pro",
        "external_customer_id" => "customer-1",
        "code" => "credits",
        "name" => "Credits",
        "invoice_display_name" => nil,
        "currency" => "USD",
        "tax_application" => "tax_on_consumption",
        "priority" => 10,
        "scope" => [{"type" => "contract", "fee_types" => ["metered"]}],
        "top_up_min_amount_cents" => nil,
        "top_up_max_amount_cents" => nil,
        "balance_cents" => 0,
        "ongoing_balance_cents" => 0,
        "credits_balance" => "0.00",
        "credits_ongoing_balance" => "0.00",
        "last_ongoing_balance_sync_at" => nil,
        "terminated_at" => nil,
        "created_at" => wallet.created_at.iso8601(precision),
        "updated_at" => wallet.updated_at.iso8601(precision),
        "deleted_at" => nil,
        "metadata" => {"_aj_globalid" => "team-1"},
        "taxes" => [{
          "lago_id" => tax.id, "name" => "VAT", "code" => "vat", "rate" => 20.0, "description" => nil,
          "created_at" => tax.created_at.iso8601(precision), "updated_at" => tax.updated_at.iso8601(precision), "deleted_at" => nil
        }]
      }
    }
  end
end
