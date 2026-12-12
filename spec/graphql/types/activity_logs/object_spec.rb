# frozen_string_literal: true

require "rails_helper"

RSpec.describe Types::ActivityLogs::Object do
  subject { described_class }

  it do
    expect(subject).to have_field(:activity_id).of_type("ID!")
    expect(subject).to have_field(:activity_object).of_type("JSON")
    expect(subject).to have_field(:activity_object_changes).of_type("JSON")
    expect(subject).to have_field(:activity_source).of_type("ActivitySourceEnum!")
    expect(subject).to have_field(:activity_type).of_type("ActivityTypeEnum!")
    expect(subject).to have_field(:api_key).of_type("SanitizedApiKey")
    expect(subject).to have_field(:created_at).of_type("ISO8601DateTime!")
    expect(subject).to have_field(:external_customer_id).of_type("String")
    expect(subject).to have_field(:external_subscription_id).of_type("String")
    expect(subject).to have_field(:logged_at).of_type("ISO8601DateTime!")
    expect(subject).to have_field(:organization).of_type("Organization")
    expect(subject).to have_field(:resource).of_type("ActivityLogResourceObject")
    expect(subject).to have_field(:user_email).of_type("String")
  end

  describe "#resource", clickhouse: true do
    subject(:resource) { described_class.authorized_new(activity_log, context).resource }

    let(:context) { GraphQL::Query.new(LagoApiSchema, "{ __typename }").context }
    let(:membership) { create(:membership) }
    let(:credit_allocation) { create(:plan_wallet_credit_allocation, organization: membership.organization) }
    let(:activity_log) do
      build(:clickhouse_activity_log, membership:, resource: credit_allocation, activity_type: "plan_wallet_credit_allocation.created")
    end

    it "resolves a plan credit allocation, which has no GraphQL type, to nil" do
      expect(activity_log.resource).to eq(credit_allocation)
      expect(resource).to be_nil
    end
  end
end
