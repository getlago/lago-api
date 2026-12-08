# frozen_string_literal: true

require "rails_helper"

RSpec.describe OrderForms::Premium do
  describe ".enabled_organizations" do
    subject(:organizations) { described_class.enabled_organizations }

    let(:flagged_organization) { create(:organization, feature_flags: ["order_forms"]) }
    let(:unflagged_organization) { create(:organization, feature_flags: []) }

    before do
      flagged_organization
      unflagged_organization
    end

    context "with a premium license", :premium do
      it "returns only the organizations with the order_forms flag" do
        expect(organizations).to match_array([flagged_organization])
      end
    end

    context "without a premium license" do
      it "returns no organization" do
        expect(organizations).to be_empty
      end
    end

    describe "agreement with order_forms_enabled?" do
      let(:checker) do
        Class.new do
          include OrderForms::Premium

          def enabled?(organization)
            order_forms_enabled?(organization)
          end
        end.new
      end

      shared_examples "agrees with order_forms_enabled? for each organization" do
        it "agrees with order_forms_enabled? for each organization" do
          [flagged_organization, unflagged_organization].each do |organization|
            expect(organization.in?(organizations)).to eq(checker.enabled?(organization))
          end
        end
      end

      context "with a premium license", :premium do
        it_behaves_like "agrees with order_forms_enabled? for each organization"
      end

      context "without a premium license" do
        it_behaves_like "agrees with order_forms_enabled? for each organization"
      end
    end
  end
end
