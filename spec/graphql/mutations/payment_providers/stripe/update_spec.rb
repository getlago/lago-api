# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::PaymentProviders::Stripe::Update do
  let(:required_permission) { "organization:integrations:update" }
  let(:stripe_provider) { create(:stripe_provider, organization: membership.organization) }
  let(:success_redirect_url) { Faker::Internet.url }
  let(:mutation) do
    <<-GQL
      mutation($input: UpdateStripePaymentProviderInput!) {
        updateStripePaymentProvider(input: $input) {
          id
          successRedirectUrl
          supports3ds
          requireTermsOfServiceConsent
          sellerProfile
          invoiceInStripe
        }
      }
    GQL
  end

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:membership) { create_default(:membership) }

  before { stripe_provider }

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "organization:integrations:update"

  it "updates an stripe provider" do
    result = execute_graphql(
      current_user: membership.user,
      current_organization: membership.organization,
      # You wouldn't have `create` without `view` permission
      # `view` is necessary to retrieve the created record in the response
      permissions: [required_permission, "organization:integrations:view"],
      query: mutation,
      variables: {
        input: {
          id: stripe_provider.id,
          successRedirectUrl: success_redirect_url,
          supports3ds: true,
          requireTermsOfServiceConsent: true,
          sellerProfile: "profile_test_123"
        }
      }
    )

    result_data = result["data"]["updateStripePaymentProvider"]

    expect(result_data["successRedirectUrl"]).to eq(success_redirect_url)
    expect(result_data["supports3ds"]).to eq(true)
    expect(result_data["requireTermsOfServiceConsent"]).to eq(true)
    expect(result_data["sellerProfile"]).to eq("profile_test_123")
    expect(result_data["invoiceInStripe"]).to eq(false)
    expect(PaymentProviders::Stripe::RefreshWebhookJob).not_to have_been_enqueued
  end

  context "when invoice in Stripe is sent" do
    def update(invoice_in_stripe)
      execute_graphql(
        current_user: membership.user,
        current_organization: membership.organization,
        permissions: required_permission,
        query: mutation,
        variables: {input: {id: stripe_provider.id, invoiceInStripe: invoice_in_stripe}}
      )
    end

    context "with the product catalog" do
      let(:membership) { create(:membership, organization: create(:organization, feature_flags: ["product_catalog"])) }

      it "turns the option on and refreshes the webhook endpoint once committed" do
        result = nil

        expect { result = update(true) }
          .to have_enqueued_job_after_commit(PaymentProviders::Stripe::RefreshWebhookJob).with(stripe_provider)

        expect(result["data"]["updateStripePaymentProvider"]["invoiceInStripe"]).to eq(true)
        expect(stripe_provider.reload.invoice_in_stripe).to be(true)
      end
    end

    it "refuses to turn the option on without the product catalog" do
      result = update(true)

      expect(result["errors"].first.dig("extensions", "code")).to eq("feature_unavailable")
      expect(stripe_provider.reload.invoice_in_stripe).to be(false)
      expect(PaymentProviders::Stripe::RefreshWebhookJob).not_to have_been_enqueued
    end

    context "when the option is on" do
      let(:stripe_provider) { create(:stripe_provider, organization: membership.organization, invoice_in_stripe: true) }

      it "turns the option off on null and refreshes the webhook endpoint once committed" do
        result = nil

        expect { result = update(nil) }
          .to have_enqueued_job_after_commit(PaymentProviders::Stripe::RefreshWebhookJob).with(stripe_provider)

        expect(result["data"]["updateStripePaymentProvider"]["invoiceInStripe"]).to eq(false)
        expect(stripe_provider.reload.invoice_in_stripe).to be(false)
      end
    end
  end

  context "when a secret key is sent" do
    let(:stripe_provider) { create(:stripe_provider, organization: membership.organization, secret_key: "sk_test_old") }

    def update(secret_key)
      execute_graphql(
        current_user: membership.user,
        current_organization: membership.organization,
        permissions: required_permission,
        query: mutation,
        variables: {input: {id: stripe_provider.id, secretKey: secret_key}}
      )
    end

    it "rotates the key of the same provider and hands its webhook endpoint to the rotation job once committed" do
      result = nil

      expect { result = update("sk_test_new") }
        .to have_enqueued_job_after_commit(PaymentProviders::Stripe::RotateKeyWebhookJob).with(stripe_provider)

      expect(result["data"]["updateStripePaymentProvider"]["id"]).to eq(stripe_provider.id)
      expect(stripe_provider.reload.secret_key).to eq("sk_test_new")
    end

    it "ignores a masked key" do
      result = update("#{Types::ObfuscatedStringType::PREFIX}old")

      expect(result["data"]["updateStripePaymentProvider"]["id"]).to eq(stripe_provider.id)
      expect(stripe_provider.reload.secret_key).to eq("sk_test_old")
      expect(PaymentProviders::Stripe::RegisterWebhookJob).not_to have_been_enqueued
      expect(PaymentProviders::Stripe::RotateKeyWebhookJob).not_to have_been_enqueued
    end
  end

  context "when success redirect url is nil" do
    it "removes success redirect url from the provider" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: membership.organization,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            id: stripe_provider.id,
            successRedirectUrl: nil
          }
        }
      )

      result_data = result["data"]["updateStripePaymentProvider"]

      expect(result_data["successRedirectUrl"]).to eq(nil)
    end
  end
end
