# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::PaymentProviders::Whop::Update do
  let(:required_permission) { "organization:integrations:update" }
  let(:membership) { create(:membership) }
  let(:whop_provider) { create(:whop_provider, organization: membership.organization) }

  let(:mutation) do
    <<-GQL
      mutation($input: UpdateWhopPaymentProviderInput!) {
        updateWhopPaymentProvider(input: $input) {
          id name successRedirectUrl
        }
      }
    GQL
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "organization:integrations:update"

  it "updates the Whop provider" do
    result = execute_graphql(
      current_user: membership.user,
      current_organization: membership.organization,
      permissions: [required_permission, "organization:integrations:view"],
      query: mutation,
      variables: {input: {id: whop_provider.id, name: "Whop EU", successRedirectUrl: "https://example.com/eu"}}
    )

    expect(result["data"]["updateWhopPaymentProvider"]).to include(
      "id" => whop_provider.id,
      "name" => "Whop EU",
      "successRedirectUrl" => "https://example.com/eu"
    )
  end

  it "rotates the API key" do
    result = execute_graphql(
      current_user: membership.user,
      current_organization: membership.organization,
      permissions: required_permission,
      query: mutation,
      variables: {input: {id: whop_provider.id, apiKey: "apik_new"}}
    )

    expect(result["data"]["updateWhopPaymentProvider"]["id"]).to eq(whop_provider.id)
    expect(whop_provider.reload.api_key).to eq("apik_new")
  end
end
