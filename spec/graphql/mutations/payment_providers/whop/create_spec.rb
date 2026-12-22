# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::PaymentProviders::Whop::Create do
  let(:required_permission) { "organization:integrations:create" }
  let(:membership) { create(:membership) }

  let(:mutation) do
    <<-GQL
      mutation($input: AddWhopPaymentProviderInput!) {
        addWhopPaymentProvider(input: $input) {
          id code name accountId apiKey sandbox successRedirectUrl
        }
      }
    GQL
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "organization:integrations:create"

  it "creates a Whop provider" do
    result = execute_graphql(
      current_user: membership.user,
      current_organization: membership.organization,
      permissions: [required_permission, "organization:integrations:view"],
      query: mutation,
      variables: {
        input: {
          code: "whop_1",
          name: "Whop",
          apiKey: "apik_1234567890",
          accountId: "biz_Lago1234567890",
          sandbox: false,
          successRedirectUrl: "https://example.com/success"
        }
      }
    )

    result_data = result["data"]["addWhopPaymentProvider"]
    expect(result_data).to include(
      "code" => "whop_1",
      "name" => "Whop",
      "accountId" => "biz_Lago1234567890",
      "sandbox" => false,
      "successRedirectUrl" => "https://example.com/success"
    )
    expect(result_data["apiKey"]).not_to eq("apik_1234567890")
  end
end
