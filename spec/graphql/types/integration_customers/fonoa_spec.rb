# frozen_string_literal: true

require "rails_helper"

RSpec.describe Types::IntegrationCustomers::Fonoa do
  subject { described_class }

  it do
    expect(subject).to have_field(:id).of_type("ID!")
    expect(subject).to have_field(:category).of_type("IntegrationConnectionCategoryEnum")
    expect(subject).to have_field(:code).of_type("String")
    expect(subject).to have_field(:external_customer_id).of_type("String")
    expect(subject).to have_field(:integration_code).of_type("String")
    expect(subject).to have_field(:integration_id).of_type("ID")
    expect(subject).to have_field(:integration_type).of_type("IntegrationTypeEnum")
    expect(subject).to have_field(:is_default).of_type("Boolean!")
    expect(subject).to have_field(:sync_with_provider).of_type("Boolean")
  end

  describe "#sync_with_provider" do
    subject(:sync_with_provider) { described_class.authorized_new(integration_customer, context).sync_with_provider }

    let(:context) { GraphQL::Query.new(LagoApiSchema, "{ __typename }").context }
    let(:integration_customer) { create(:fonoa_customer) }

    it "is always false" do
      expect(sync_with_provider).to be(false)
    end
  end
end
