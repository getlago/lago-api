# frozen_string_literal: true

require "rails_helper"

RSpec.describe Entitlement::Feature do
  subject { build(:feature) }

  it { expect(described_class).to be_soft_deletable }

  describe "associations" do
    it do
      expect(subject).to belong_to(:organization)
      expect(subject).to have_many(:privileges).class_name("Entitlement::Privilege").dependent(:destroy)
      expect(subject).to have_many(:entitlements).class_name("Entitlement::Entitlement").dependent(:destroy)
      expect(subject).to have_many(:entitlement_values).through(:entitlements).source(:values).class_name("Entitlement::EntitlementValue").dependent(:destroy)
      expect(subject).to have_many(:plans).through(:entitlements)
      expect(subject).to have_many(:catalog_plans).through(:entitlements)
    end
  end

  describe "validations" do
    it do
      expect(subject).to validate_presence_of(:code)
      expect(subject).to validate_length_of(:code).is_at_most(255)
      expect(subject).to validate_length_of(:name).is_at_most(255)
      expect(subject).to validate_length_of(:description).is_at_most(600)
    end

    [123, true, false, ["a"]].each do |code|
      it "refuses #{code.inspect} as a code, which the cast would turn into a string" do
        feature = build(:feature, code:)

        expect(feature).not_to be_valid
        expect(feature.errors.details[:code]).to include({error: :invalid})
      end
    end
  end

  describe "#ordered_privileges" do
    subject(:feature) { create(:feature) }

    let(:other_feature) { create(:feature, organization: feature.organization) }
    let(:newest) { create(:privilege, feature:, created_at: 1.day.ago) }
    let(:oldest) { create(:privilege, feature:, created_at: 3.days.ago) }
    let(:same_time_ids) { Array.new(2) { SecureRandom.uuid }.sort }
    let(:tie_high) { create(:privilege, feature:, id: same_time_ids.last, created_at: 2.days.ago.beginning_of_minute) }
    let(:tie_low) { create(:privilege, feature:, id: same_time_ids.first, created_at: tie_high.created_at) }

    before do
      newest
      oldest
      tie_high
      tie_low
      create(:privilege, feature: other_feature)
      create(:privilege, feature:, deleted_at: Time.current)
    end

    it "returns the kept privileges of the feature newest first, then by id" do
      expect(feature.ordered_privileges).to eq([newest, tie_low, tie_high, oldest])
    end
  end

  describe "#subscriptions_count" do
    context "when subscriptions_count is not preloaded" do
      let_it_be(:organization) { create_default(:organization) }

      it "calculates the number of subscriptions" do
        expect(subject.subscriptions_count).to eq(0)
        entitlement = create(:entitlement, feature: subject)
        create(:subscription, plan: entitlement.plan)
        create(:subscription, :pending, plan: entitlement.plan)
        create(:subscription, :terminated, plan: entitlement.plan)
        create(:subscription, :canceled, plan: entitlement.plan)
        expect(subject.subscriptions_count).to eq(2)
        create(:subscription, plan: create(:plan, parent: entitlement.plan))
        create(:subscription, :pending, plan: create(:plan, parent: entitlement.plan))
        create(:subscription, :terminated, plan: create(:plan, parent: entitlement.plan))
        create(:subscription, :canceled, plan: create(:plan, parent: entitlement.plan))
        expect(subject.subscriptions_count).to eq(4)
      end
    end

    context "with subscription feature overrides" do
      let_it_be(:organization) { create_default(:organization) }
      let(:plan) { create(:plan, organization:) }
      let(:subscription) { create(:subscription, organization:, plan: create(:plan, organization:, parent: plan)) }
      let(:direct) { create(:feature, organization:) }
      let(:removed) { create(:feature, organization:) }
      let(:overridden) { create(:feature, organization:) }
      let(:features) { [direct, removed, overridden] }

      before do
        create(:entitlement, :subscription, organization:, subscription:, feature: direct)
        create(:entitlement, organization:, plan:, feature: removed)
        create(:subscription_feature_removal, organization:, subscription:, feature: removed)
        create(:entitlement, organization:, plan:, feature: overridden)
        create(:entitlement, :subscription, organization:, subscription:, feature: overridden)
        create(:subscription_feature_removal, organization:, subscription:, feature: overridden, deleted_at: 1.day.ago)
      end

      it "includes direct grants, excludes removed features and counts an overridden plan feature once" do
        expect(features.map(&:subscriptions_count)).to eq([1, 0, 1])
        described_class.preload_subscriptions_count(organization, features)
        expect(features.map(&:subscriptions_count)).to eq([1, 0, 1])
      end
    end

    context "when subscriptions_count is preloaded" do
      before { subject.subscriptions_count = 100 }

      it "returns the preloaded value" do
        expect(subject.subscriptions_count).to eq(100)
      end
    end
  end

  describe ".preload_subscriptions_count" do
    subject { described_class.preload_subscriptions_count(organization, features) }

    let(:organization) { build(:organization) }

    let(:feature1) { build_stubbed(:feature, organization:) }
    let(:feature2) { build_stubbed(:feature, organization:) }
    let(:feature3) { build_stubbed(:feature, organization:) }

    let(:features) { [feature1, feature2, feature3] }

    let(:subscriptions_count) do
      {
        feature2.id => 5,
        feature3.id => 10
      }
    end

    before do
      allow(Entitlement::Feature::SubscriptionsCountQuery).to receive(:call).and_return(subscriptions_count)
    end

    it "preloads subscriptions_count values and sets them to features" do
      subject

      expect(feature1.subscriptions_count).to eq(0)
      expect(feature2.subscriptions_count).to eq(5)
      expect(feature3.subscriptions_count).to eq(10)
    end
  end
end
