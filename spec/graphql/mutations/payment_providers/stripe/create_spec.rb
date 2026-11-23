# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::PaymentProviders::Stripe::Create do
  let(:required_permission) { "organization:integrations:create" }
  let(:membership) { create(:membership) }

  let(:mutation) do
    <<-GQL
      mutation($input: AddStripePaymentProviderInput!) {
        addStripePaymentProvider(input: $input) {
          id
          secretKey
          code
          name
          successRedirectUrl
          supports3ds
          requireTermsOfServiceConsent
          sellerProfile
        }
      }
    GQL
  end

  let(:code) { "stripe_1" }
  let(:name) { "Stripe 1" }
  let(:secret_key) { "sk_12345678901234567890" }
  let(:success_redirect_url) { Faker::Internet.url }

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "organization:integrations:create"

  it "creates a stripe provider" do
    result = execute_graphql(
      current_user: membership.user,
      current_organization: membership.organization,
      # You wouldn't have `create` without `view` permission
      # `view` is necessary to retrieve the created record in the response
      permissions: [required_permission, "organization:integrations:view"],
      query: mutation,
      variables: {
        input: {
          secretKey: secret_key,
          code:,
          name:,
          successRedirectUrl: success_redirect_url,
          supports3ds: true,
          requireTermsOfServiceConsent: true,
          sellerProfile: "profile_test_123"
        }
      }
    )

    result_data = result["data"]["addStripePaymentProvider"]

    expect(result_data["id"]).to be_present
    expect(result_data["secretKey"]).to eq("••••••••…890")
    expect(result_data["code"]).to eq(code)
    expect(result_data["name"]).to eq(name)
    expect(result_data["successRedirectUrl"]).to eq(success_redirect_url)
    expect(result_data["supports3ds"]).to eq(true)
    expect(result_data["requireTermsOfServiceConsent"]).to eq(true)
    expect(result_data["sellerProfile"]).to eq("profile_test_123")
  end

  context "with a sandbox organization" do
    let(:membership) { create(:membership, organization: create(:organization, :sandbox)) }

    it "refuses a live key" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: membership.organization,
        permissions: [required_permission, "organization:integrations:view"],
        query: mutation,
        variables: {input: {secretKey: "sk_live_123", code:, name:}}
      )

      expect(result["errors"]).to be_present
      expect(result["errors"].first["extensions"]).to include(
        "code" => "unprocessable_entity",
        "details" => {"secretKey" => ["sandbox_requires_test_credentials"]}
      )
      expect(membership.organization.payment_providers).to be_empty
    end
  end

  context "when the organization is the shadow of a migration" do
    subject(:result) do
      execute_graphql(
        current_user: membership.user,
        current_organization: membership.organization,
        permissions: [required_permission, "organization:integrations:view"],
        query: mutation,
        variables: {input: {secretKey: secret_key, code:, name:}}
      )
    end

    before do
      create(:billing_engine_migration, organization: create(:organization), shadow_organization: membership.organization)
    end

    it "refuses with shadow_organization_outbound_disabled" do
      expect { result }.not_to change(PaymentProviders::StripeProvider, :count)

      expect_graphql_error(result:, message: "shadow_organization_outbound_disabled")
    end
  end
end
