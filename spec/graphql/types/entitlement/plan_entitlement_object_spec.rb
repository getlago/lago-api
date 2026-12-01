# frozen_string_literal: true

require "rails_helper"

RSpec.describe Types::Entitlement::PlanEntitlementObject do
  subject { described_class }

  it do
    expect(subject).to have_field(:code).of_type("String!")
    expect(subject).to have_field(:description).of_type("String")
    expect(subject).to have_field(:name).of_type("String!")
    expect(subject).to have_field(:privileges).of_type("[PlanEntitlementPrivilegeObject!]!")
  end

  describe "#privileges" do
    subject(:privileges) { run_graphql_field("PlanEntitlement.privileges", entitlement) }

    let(:organization) { create(:organization) }
    let(:feature) { create(:feature, organization:) }
    let(:created_at) { Time.zone.parse("2026-09-04T10:00:00Z") }
    let(:older_privilege) { create(:privilege, organization:, feature:, created_at: created_at - 1.day) }
    let(:newer_privilege) { create(:privilege, organization:, feature:, created_at:) }

    # The value of the older privilege is written first, so that the two orders differ.
    let(:older_privilege_value) { create(:entitlement_value, organization:, entitlement:, privilege: older_privilege, created_at: created_at - 2.days) }
    let(:newer_privilege_value) { create(:entitlement_value, organization:, entitlement:, privilege: newer_privilege, created_at: created_at - 1.day) }

    before do
      newer_privilege_value
      older_privilege_value
    end

    context "with a catalog plan entitlement" do
      let(:entitlement) { create(:entitlement, :catalog_plan, organization:, feature:) }

      it "returns the values with the newest privilege first" do
        expect(privileges).to eq([newer_privilege_value, older_privilege_value])
      end
    end

    context "with a legacy plan entitlement" do
      let(:entitlement) { create(:entitlement, organization:, feature:, plan: create(:plan, organization:)) }

      it "returns the values by creation, oldest first" do
        expect(privileges).to eq([older_privilege_value, newer_privilege_value])
      end
    end
  end
end
