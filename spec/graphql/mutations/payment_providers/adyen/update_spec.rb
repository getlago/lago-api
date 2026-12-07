# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::PaymentProviders::Adyen::Update do
  let(:required_permission) { "organization:integrations:update" }
  let(:adyen_provider) { create(:adyen_provider, organization: membership.organization) }
  let(:success_redirect_url) { Faker::Internet.url }
  let(:mutation) do
    <<-GQL
      mutation($input: UpdateAdyenPaymentProviderInput!) {
        updateAdyenPaymentProvider(input: $input) {
          id,
          successRedirectUrl
        }
      }
    GQL
  end

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:membership) { create_default(:membership) }

  before { adyen_provider }

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "organization:integrations:update"

  it "updates an adyen provider" do
    result = execute_graphql(
      current_user: membership.user,
      current_organization: membership.organization,
      # You wouldn't have `create` without `view` permission
      # `view` is necessary to retrieve the created record in the response
      permissions: [required_permission, "organization:integrations:view"],
      query: mutation,
      variables: {
        input: {
          id: adyen_provider.id,
          successRedirectUrl: success_redirect_url
        }
      }
    )

    result_data = result["data"]["updateAdyenPaymentProvider"]

    expect(result_data["successRedirectUrl"]).to eq(success_redirect_url)
  end

  context "when success redirect url is nil" do
    it "removes success redirect url from the provider" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: membership.organization,
        # You wouldn't have `create` without `view` permission
        # `view` is necessary to retrieve the created record in the response
        permissions: [required_permission, "organization:integrations:view"],
        query: mutation,
        variables: {
          input: {
            id: adyen_provider.id,
            successRedirectUrl: nil
          }
        }
      )

      result_data = result["data"]["updateAdyenPaymentProvider"]

      expect(result_data["successRedirectUrl"]).to eq(nil)
    end
  end

  context "when credentials are sent" do
    subject(:result) do
      execute_graphql(
        current_user: membership.user,
        current_organization: membership.organization,
        permissions: [required_permission, "organization:integrations:view"],
        query: credentials_mutation,
        variables: {input:}
      )
    end

    let(:adyen_provider) do
      create(
        :adyen_provider,
        organization: membership.organization,
        api_key: "api_key_789",
        hmac_key: "hmac_key_123",
        merchant_account: "OldMerchant",
        live_prefix: "old-prefix"
      )
    end
    let(:credentials_mutation) do
      <<-GQL
        mutation($input: UpdateAdyenPaymentProviderInput!) {
          updateAdyenPaymentProvider(input: $input) {
            id
            merchantAccount
            livePrefix
          }
        }
      GQL
    end
    let(:input) do
      {
        id: adyen_provider.id,
        apiKey: "new_api_key",
        merchantAccount: "NewMerchant",
        livePrefix: "new-prefix",
        hmacKey: "new_hmac_key"
      }
    end

    it "saves them on the same provider" do
      expect { result }.not_to change(PaymentProviders::AdyenProvider, :count)

      expect(result["data"]["updateAdyenPaymentProvider"]).to eq(
        "id" => adyen_provider.id,
        "merchantAccount" => "NewMerchant",
        "livePrefix" => "new-prefix"
      )
      expect(adyen_provider.reload).to have_attributes(
        api_key: "new_api_key",
        hmac_key: "new_hmac_key",
        merchant_account: "NewMerchant",
        live_prefix: "new-prefix"
      )
    end

    context "when the keys are the masked values" do
      let(:input) do
        {
          id: adyen_provider.id,
          apiKey: "#{Types::ObfuscatedStringType::PREFIX}789",
          hmacKey: "#{Types::ObfuscatedStringType::PREFIX}123"
        }
      end

      it "keeps the stored keys" do
        expect(result["data"]["updateAdyenPaymentProvider"]["id"]).to eq(adyen_provider.id)
        expect(adyen_provider.reload).to have_attributes(
          api_key: "api_key_789",
          hmac_key: "hmac_key_123",
          merchant_account: "OldMerchant",
          live_prefix: "old-prefix"
        )
      end
    end

    context "when hmac key is nil" do
      let(:input) { {id: adyen_provider.id, hmacKey: nil} }

      it "keeps the stored hmac key, which incoming webhooks need" do
        expect(result["data"]["updateAdyenPaymentProvider"]["id"]).to eq(adyen_provider.id)
        expect(adyen_provider.reload).to have_attributes(
          api_key: "api_key_789",
          hmac_key: "hmac_key_123",
          merchant_account: "OldMerchant",
          live_prefix: "old-prefix"
        )
      end
    end
  end
end
