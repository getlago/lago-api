# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::PaymentProviders::CheckoutCom::Create do
  let(:required_permission) { "organization:integrations:create" }
  let(:membership) { create(:membership) }
  let(:organization) { membership.organization }
  let(:query) do
    <<~GRAPHQL
      mutation($input: AddCheckoutComPaymentProviderInput!) {
        addCheckoutComPaymentProvider(input: $input) {
          id
          code
          name
          apiPrefix
          processingChannelId
        }
      }
    GRAPHQL
  end
  let(:input) do
    {
      code: "checkout_com_1",
      name: "Checkout.com",
      secretKey: "sk_sbox_test_secret_key",
      webhookSecret: "webhook_signing_secret",
      apiPrefix: "abcd1234",
      processingChannelId: "pc_#{"a" * 26}",
      successRedirectUrl: "https://example.com/success"
    }
  end

  include_context "with mocked security logger"

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "organization:integrations:create"

  it "creates a Checkout.com payment provider" do
    result = execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: [required_permission, "organization:integrations:view"],
      query:,
      variables: {input:}
    )

    expect(result["data"]["addCheckoutComPaymentProvider"]).to include(
      "code" => "checkout_com_1",
      "name" => "Checkout.com",
      "apiPrefix" => "abcd1234"
    )
    expect(organization.checkout_com_payment_providers.count).to eq(1)
  end
end
