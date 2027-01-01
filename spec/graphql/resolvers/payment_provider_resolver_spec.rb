# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::PaymentProviderResolver do
  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:user) { create_default(:user) }
  let(:required_permission) { "organization:integrations:view" }
  let(:organization) { membership.organization }
  let(:stripe_provider) { create(:stripe_provider, organization:) }
  let(:query) do
    <<~GQL
      query($paymentProviderId: ID!) {
        paymentProvider(id: $paymentProviderId) {
          ... on AdyenProvider {
            id
            code
            name
            __typename
          }
          ... on CashfreeProvider {
            id
            code
            name
            __typename
          }
          ... on GocardlessProvider {
            id
            code
            name
            __typename
          }
          ... on StripeProvider {
            id
            code
            name
            __typename
          }
        }
      }
    GQL
  end

  let_it_be(:membership) { create_default(:membership) }
  let_it_be(:customer) { create_default(:customer, organization:) }

  before do
    customer
    stripe_provider
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "organization:integrations:view"

  it "returns a single payment provider" do
    result = execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query:,
      variables: {paymentProviderId: stripe_provider.id}
    )

    payment_provider_response = result["data"]["paymentProvider"]

    expect(payment_provider_response["id"]).to eq(stripe_provider.id)
    expect(payment_provider_response["code"]).to eq(stripe_provider.code)
    expect(payment_provider_response["name"]).to eq(stripe_provider.name)
  end

  context "when asking for the invoicing integration" do
    subject(:result) do
      execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query:,
        variables: {paymentProviderId: stripe_provider.id}
      )
    end

    let(:query) do
      <<~GQL
        query($paymentProviderId: ID!) {
          paymentProvider(id: $paymentProviderId) {
            ... on StripeProvider {
              id
              invoicingIntegrationId
            }
          }
        }
      GQL
    end
    let(:other_connection) { create(:stripe_provider, organization:) }

    before { create(:stripe_invoicing_integration, organization:, stripe_provider: other_connection) }

    it "returns null when the connection has none" do
      expect(result["errors"]).to be_nil
      expect(result["data"]["paymentProvider"]).to eq("id" => stripe_provider.id, "invoicingIntegrationId" => nil)
    end

    context "when the connection has one" do
      let(:invoicing_integration) { create(:stripe_invoicing_integration, organization:, stripe_provider:) }

      before { invoicing_integration }

      it "returns its id" do
        expect(result["errors"]).to be_nil
        expect(result["data"]["paymentProvider"]).to eq(
          "id" => stripe_provider.id,
          "invoicingIntegrationId" => invoicing_integration.id
        )
      end
    end
  end
end
