# frozen_string_literal: true

require "rails_helper"

RSpec.describe Webhooks::PlanEntitlements::DeletedService do
  subject(:webhook_service) { described_class.new(object: entitlement, options:) }

  let(:options) { {values: [{privilege_code: "max", value: 50}]} }

  let(:organization) { create(:organization) }
  let(:catalog_plan) { create(:catalog_plan, organization:, code: "premium") }
  let(:feature) { create(:feature, organization:, code: "seats") }
  let(:privilege) { create(:privilege, :integer_type, organization:, feature:, code: "max") }
  let(:entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature:) }

  before do
    allow(organization).to receive(:product_catalog_enabled?).and_return(true)
    # A removal discards the values of the entitlement, then the entitlement
    create(:entitlement_value, organization:, entitlement:, privilege:, value: "50").discard
    entitlement.discard
  end

  describe ".call" do
    it "creates a webhook with the discarded plan entitlement and the values it had before the delete" do
      webhook_service.call

      entitlement.reload
      expect(Webhook.order(created_at: :desc).first.payload).to eq(
        "webhook_type" => "plan_entitlement.deleted",
        "object_type" => "plan_entitlement",
        "organization_id" => organization.id,
        "plan_entitlement" => {
          "lago_id" => entitlement.id,
          "plan_code" => "premium",
          "feature_code" => "seats",
          "values" => [{"privilege_code" => "max", "value" => 50}],
          "created_at" => entitlement.created_at.iso8601,
          "updated_at" => entitlement.updated_at.iso8601,
          "deleted_at" => entitlement.deleted_at.iso8601
        }
      )
    end

    context "when the feature is discarded with the entitlement" do
      # Loaded again, as SendWebhookJob does, so that the discarded feature is not already in memory
      subject(:webhook_service) do
        described_class.new(object: Entitlement::Entitlement.with_discarded.find(entitlement.id), options:)
      end

      # The flag is stored, as the stub of the outer block does not reach the organization loaded again
      let(:organization) { create(:organization, feature_flags: ["product_catalog"]) }
      let(:options) { {values: [{privilege_code: "max", value: 50}], feature_code: "seats"} }

      before { feature.discard! }

      it "renders the feature code passed by the sender" do
        webhook_service.call

        entitlement.reload
        expect(Webhook.order(created_at: :desc).first.payload).to eq(
          "webhook_type" => "plan_entitlement.deleted",
          "object_type" => "plan_entitlement",
          "organization_id" => organization.id,
          "plan_entitlement" => {
            "lago_id" => entitlement.id,
            "plan_code" => "premium",
            "feature_code" => "seats",
            "values" => [{"privilege_code" => "max", "value" => 50}],
            "created_at" => entitlement.created_at.iso8601,
            "updated_at" => entitlement.updated_at.iso8601,
            "deleted_at" => entitlement.deleted_at.iso8601
          }
        )
      end
    end

    context "without the values before the delete" do
      let(:options) { {} }

      it "renders the values left on the entitlement" do
        webhook_service.call

        expect(Webhook.order(created_at: :desc).first.payload.dig("plan_entitlement", "values")).to eq([])
      end
    end
  end
end
