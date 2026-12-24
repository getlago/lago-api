# frozen_string_literal: true

require "rails_helper"

RSpec.describe Webhooks::Contracts::StartedService do
  subject(:webhook_service) { described_class.new(object: contract) }

  let(:contract) do
    create(
      :contract,
      external_id: "contract_external_id",
      name: "Annual agreement",
      status: :active,
      billing_anchor_date: Date.new(2026, 1, 1),
      started_at: Time.zone.parse("2026-01-01T00:00:00Z"),
      consolidate_invoice: false,
      purchase_order_number: "PO-123",
      skip_invoice_custom_sections: true
    )
  end
  let(:rate_card) do
    create(:rate_card, organization: contract.organization, code: "standard",
      product: create(:product, :fixed, organization: contract.organization, code: "platform"))
  end
  let(:billing_timezone) { nil }
  let(:applied_rate_card) do
    create(
      :contract_rate_card,
      organization: contract.organization,
      contract:,
      rate_card:,
      billing_timezone:,
      units: 2,
      next_billing_at: Time.zone.parse("2026-02-01T00:00:00Z"),
      effective_date: Date.new(2026, 1, 1),
      billing_anchor_date: Date.new(2026, 1, 1)
    )
  end

  before do
    allow(contract.organization).to receive(:product_catalog_enabled?).and_return(true)
    applied_rate_card
  end

  shared_examples "a contract.started webhook" do
    it "creates a webhook with every serialized contract field" do
      webhook_service.call

      webhook = Webhook.order(created_at: :desc).first
      expect(webhook.payload).to eq(
        "webhook_type" => "contract.started",
        "object_type" => "contract",
        "organization_id" => contract.organization_id,
        "contract" => {
          "lago_id" => contract.id,
          "external_id" => "contract_external_id",
          "code" => contract.code,
          "lago_customer_id" => contract.customer_id,
          "external_customer_id" => contract.customer.external_id,
          "name" => "Annual agreement",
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
          "taxes" => [],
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

  describe ".call" do
    it_behaves_like "a contract.started webhook"

    context "when the contract is active before the card's local midnight" do
      let(:billing_timezone) { "America/New_York" }

      around { |example| travel_to(Time.utc(2026, 1, 1)) { example.run } }

      it_behaves_like "a contract.started webhook"
    end
  end
end
