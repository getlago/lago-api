# frozen_string_literal: true

RSpec.shared_context "with plan wallet webhooks" do
  let(:feature_flags) { %w[product_catalog catalog_wallets] }
  let(:organization) { create(:organization, feature_flags:) }
  let(:catalog_plan) { create(:catalog_plan, organization:, code: "pro", currency: "USD") }
  let(:endpoint) { organization.webhook_endpoints.sole }
  let(:tax) { create(:tax, organization:, code: "vat", name: "VAT", rate: 20, description: nil) }
  let(:settings) do
    {
      name: "Credits", priority: 10, tax_codes: [tax.code],
      scope: [{type: "contract", fee_types: ["metered"]}], metadata: {"_aj_globalid" => "team-1"}
    }
  end
  let(:params) { settings.merge(code: "credits", currency: "USD") }

  before { endpoint.update!(event_types:) }

  def plan_wallet_payload(type, wallet)
    {
      "webhook_type" => type,
      "object_type" => "plan_wallet",
      "organization_id" => organization.id,
      "plan_wallet" => {
        "lago_id" => wallet.id,
        "plan_code" => "pro",
        "code" => "credits",
        "name" => "Credits",
        "invoice_display_name" => nil,
        "currency" => "USD",
        "tax_application" => "tax_on_consumption",
        "priority" => 10,
        "scope" => [{"type" => "contract", "fee_types" => ["metered"]}],
        "top_up_min_amount_cents" => nil,
        "top_up_max_amount_cents" => nil,
        "created_at" => wallet.created_at.iso8601,
        "updated_at" => wallet.updated_at.iso8601,
        "deleted_at" => wallet.deleted_at&.iso8601,
        "metadata" => {"_aj_globalid" => "team-1"},
        "taxes" => [{
          "lago_id" => tax.id, "name" => "VAT", "code" => "vat", "rate" => 20.0, "description" => nil,
          "created_at" => tax.created_at.iso8601, "updated_at" => tax.updated_at.iso8601, "deleted_at" => nil
        }]
      }
    }
  end
end
