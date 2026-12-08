# frozen_string_literal: true

require "rails_helper"

RSpec.describe Webhooks::Plans::DeletedService do
  subject(:webhook_service) { described_class.new(object: plan) }

  let(:organization) { create(:organization) }
  let(:plan) { create(:plan, organization:) }

  describe ".call" do
    it_behaves_like "creates webhook", "plan.deleted", "plan"

    context "when the object is a catalog plan" do
      subject(:webhook_service) { described_class.new(object: catalog_plan) }

      let(:catalog_plan) do
        create(
          :catalog_plan,
          organization:,
          name: "Startup",
          invoice_display_name: "Startup plan",
          code: "startup",
          description: "Plan for startups",
          currency: "USD",
          deleted_at: Time.current
        )
      end
      let(:expected_payload) do
        {
          "webhook_type" => "plan.deleted",
          "object_type" => "plan",
          "organization_id" => organization.id,
          "plan" => {
            "lago_id" => catalog_plan.id,
            "name" => "Startup",
            "invoice_display_name" => "Startup plan",
            "code" => "startup",
            "description" => "Plan for startups",
            "currency" => "USD",
            "applied_rate_cards_count" => 0,
            "created_at" => catalog_plan.created_at.iso8601,
            "deleted_at" => catalog_plan.deleted_at.iso8601,
            "taxes" => [
              {
                "lago_id" => tax.id,
                "name" => "VAT",
                "code" => "vat_20",
                "rate" => 20.0,
                "description" => "Standard VAT",
                "created_at" => tax.created_at.iso8601,
                "updated_at" => tax.updated_at.iso8601,
                "deleted_at" => nil
              }
            ],
            "metadata" => {"crm_id" => "123", "tier" => nil}
          }
        }
      end
      let(:tax) { create(:tax, organization:, name: "VAT", code: "vat_20", rate: 20.0, description: "Standard VAT") }

      before do
        create(:plan_applied_tax, :catalog_plan, catalog_plan:, tax:, organization:)
        create(:item_metadata, owner: catalog_plan, organization:, value: {"crm_id" => "123", "tier" => nil})
      end

      it "creates a webhook with every serialized catalog plan field" do
        webhook_service.call

        webhook = Webhook.order(created_at: :desc).first
        expect(webhook.payload).to eq(expected_payload)
      end

      context "when the catalog plan has an entitlement" do
        before do
          feature = create(:feature, organization:, code: "seats")
          privilege = create(:privilege, :integer_type, organization:, feature:, code: "max")
          entitlement = create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature:)
          create(:entitlement_value, organization:, entitlement:, privilege:, value: "50")
        end

        it "sends the same payload, without the entitlements of the plan" do
          webhook_service.call

          expect(Webhook.order(created_at: :desc).first.payload).to eq(expected_payload)
        end
      end
    end
  end
end
