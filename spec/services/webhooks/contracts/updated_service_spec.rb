# frozen_string_literal: true

require "rails_helper"

RSpec.describe Webhooks::Contracts::UpdatedService do
  subject(:webhook_service) { described_class.new(object: contract) }

  let(:contract) { create(:contract, external_id: "contract_external_id", name: "Original agreement", status: :active, billing_anchor_date: Date.new(2026, 1, 1), started_at: Time.zone.parse("2026-01-01T00:00:00Z"), consolidate_invoice: false, purchase_order_number: "PO-123", skip_invoice_custom_sections: true) }
  let(:rate_card) do
    create(:rate_card, organization: contract.organization, code: "standard",
      product: create(:product, organization: contract.organization, code: "platform"))
  end
  let(:applied_rate_card) do
    create(:contract_rate_card, organization: contract.organization, contract:, rate_card:, units: 2,
      effective_date: Date.new(2026, 1, 1), billing_anchor_date: Date.new(2026, 1, 1), next_billing_at: Time.zone.parse("2026-02-01T00:00:00Z"))
  end

  let(:tax) do
    create(:tax, organization: contract.organization, name: "VAT", code: "vat_20", rate: 20.0, description: "French VAT",
      created_at: Time.zone.parse("2026-01-01T00:00:00Z"), updated_at: Time.zone.parse("2026-01-02T00:00:00Z"))
  end

  before do
    allow(contract.organization).to receive(:product_catalog_enabled?).and_return(true)
    applied_rate_card
    create(:contract_applied_tax, contract:, tax:)
    contract.update!(name: "Updated agreement")
  end

  describe ".call" do
    it "creates a webhook with every serialized contract field" do
      webhook_service.call

      webhook = Webhook.order(created_at: :desc).first
      expect(webhook.payload).to eq(
        "webhook_type" => "contract.updated",
        "object_type" => "contract",
        "organization_id" => contract.organization_id,
        "contract" => {
          "lago_id" => contract.id,
          "external_id" => "contract_external_id",
          "code" => contract.code,
          "lago_customer_id" => contract.customer_id,
          "external_customer_id" => contract.customer.external_id,
          "name" => "Updated agreement",
          "plan_code" => nil,
          "sync_from_plan" => false,
          "currency" => "EUR",
          "status" => "active",
          "consolidate_invoice" => false,
          "purchase_order_number" => "PO-123",
          "billing_anchor_date" => "2026-01-01",
          "effective_billing_anchor_date" => "2026-01-01",
          "started_at" => "2026-01-01T00:00:00Z",
          "ended_at" => nil,
          "terminated_at" => nil,
          "canceled_at" => nil,
          "skip_invoice_custom_sections" => true,
          "connections" => {
            "payment" => {"behavior" => "inherit", "code" => nil},
            "tax" => {"behavior" => "inherit", "code" => nil},
            "accounting" => {"behavior" => "inherit", "code" => nil},
            "crm" => {"behavior" => "inherit", "code" => nil}
          },
          "created_at" => contract.created_at.iso8601,
          "updated_at" => contract.updated_at.iso8601,
          "taxes" => [{
            "lago_id" => tax.id,
            "name" => "VAT",
            "code" => "vat_20",
            "rate" => 20.0,
            "description" => "French VAT",
            "created_at" => "2026-01-01T00:00:00Z",
            "updated_at" => "2026-01-02T00:00:00Z",
            "deleted_at" => nil
          }],
          "applied_rate_cards" => [{
            "lago_id" => applied_rate_card.id,
            "external_contract_id" => "contract_external_id",
            "rate_card_code" => "standard",
            "product_code" => "platform",
            "product_filter_code" => nil,
            "units" => "2.0",
            "scheduled_units" => nil,
            "scheduled_units_effective_at" => nil,
            "effective_date" => "2026-01-01",
            "billing_anchor_date" => "2026-01-01",
            "billing_scope" => "cycle",
            "next_billing_at" => "2026-02-01T00:00:00Z",
            "created_at" => applied_rate_card.created_at.iso8601,
            "updated_at" => applied_rate_card.updated_at.iso8601,
            "deleted_at" => nil
          }]
        }
      )
    end
  end
end
