# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::StripeService do
  subject(:stripe_service) { described_class.new(membership.user) }

  include_context "with mocked security logger"

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:membership) { create(:membership) }

  let(:code) { "code_1" }
  let(:name) { "Name 1" }
  let(:public_key) { SecureRandom.uuid }
  let(:secret_key) { SecureRandom.uuid }
  let(:success_redirect_url) { Faker::Internet.url }

  describe ".create_or_update" do
    it "creates a stripe provider" do
      expect do
        result = stripe_service.create_or_update(
          organization_id: organization.id,
          secret_key:,
          code:,
          name:,
          success_redirect_url:,
          supports_3ds: true,
          require_terms_of_service_consent: true,
          seller_profile: "profile_test_123"
        )

        expect(PaymentProviders::Stripe::RegisterWebhookJob).to have_been_enqueued
          .with(result.stripe_provider)
        expect(result.stripe_provider.supports_3ds).to be(true)
        expect(result.stripe_provider.require_terms_of_service_consent).to be(true)
        expect(result.stripe_provider.seller_profile).to eq("profile_test_123")
      end.to change(PaymentProviders::StripeProvider, :count).by(1)
    end

    it "registers the Stripe webhook endpoint once the provider is committed" do
      expect { stripe_service.create_or_update(organization_id: organization.id, secret_key:, code:, name:) }
        .to have_enqueued_job_after_commit(PaymentProviders::Stripe::RegisterWebhookJob)
    end

    it_behaves_like "produces a security log", "integration.created" do
      before do
        stripe_service.create_or_update(
          organization_id: organization.id,
          secret_key:,
          code:,
          name:,
          success_redirect_url:,
          supports_3ds: true
        )
      end
    end

    it_behaves_like "refused on a shadow organization", PaymentProviders::StripeProvider do
      subject { stripe_service.create_or_update(organization_id: organization.id, secret_key:, code:, name:, success_redirect_url:) }
    end

    context "when code was changed" do
      let(:new_code) { "updated_code_2" }
      let(:stripe_customer) { create(:stripe_customer, payment_provider:, customer:) }
      let(:customer) { create(:customer, organization:) }

      let(:payment_provider) do
        create(
          :stripe_provider,
          organization:,
          code:,
          name:,
          secret_key: "secret"
        )
      end

      before { stripe_customer }

      it "updates payment provider codes of all customers" do
        freeze_time do
          result = stripe_service.create_or_update(
            id: payment_provider.id,
            organization_id: organization.id,
            code: new_code,
            name:,
            secret_key: "secret"
          )

          expect(result).to be_success
          expect(result.stripe_provider.customers.first).to have_attributes(payment_provider_code: new_code, updated_at: Time.current)
        end
      end

      it "refreshes the Stripe webhook endpoint once the new code is committed" do
        expect do
          stripe_service.create_or_update(id: payment_provider.id, organization_id: organization.id, code: new_code, name:)
        end.to have_enqueued_job_after_commit(PaymentProviders::Stripe::RefreshWebhookJob).with(payment_provider)
      end

      it "updates the payment provider code of the agent storefronts using it" do
        storefront = create(:agent_storefront_integration, organization:, stripe_provider: payment_provider)

        result = stripe_service.create_or_update(
          id: payment_provider.id,
          organization_id: organization.id,
          code: new_code,
          name:
        )

        expect(result).to be_success
        expect(storefront.reload.payment_provider_code).to eq(new_code)
      end

      it "updates an agent storefront that would fail its own validations" do
        storefront = build(:agent_storefront_integration, organization:, stripe_provider: payment_provider, resource_endpoint: "http://api.acme.example")
        storefront.save!(validate: false)

        result = stripe_service.create_or_update(
          id: payment_provider.id,
          organization_id: organization.id,
          code: new_code,
          name:
        )

        expect(result).to be_success
        expect(storefront.reload.payment_provider_code).to eq(new_code)
      end
    end

    context "when organization already have a stripe provider" do
      let(:stripe_provider) do
        create(
          :stripe_provider,
          organization:,
          code:,
          name:,
          webhook_id: "we_123456",
          secret_key: "secret"
        )
      end

      before do
        stripe_provider
      end

      it "updates the existing provider" do
        result = stripe_service.create_or_update(
          organization_id: organization.id,
          secret_key: "new_key",
          code:,
          name:,
          success_redirect_url:,
          seller_profile: "profile_test_123"
        )

        expect(result).to be_success

        expect(result.stripe_provider.id).to eq(stripe_provider.id)
        expect(result.stripe_provider.secret_key).to eq("secret")
        expect(result.stripe_provider.code).to eq(code)
        expect(result.stripe_provider.name).to eq(name)
        expect(result.stripe_provider.success_redirect_url).to eq(success_redirect_url)
        expect(result.stripe_provider.seller_profile).to eq("profile_test_123")

        expect(PaymentProviders::Stripe::RegisterWebhookJob).not_to have_been_enqueued
      end

      it "clears a blank seller profile" do
        stripe_provider.update!(seller_profile: "profile_test_123")

        result = stripe_service.create_or_update(organization_id: organization.id, code:, name:, seller_profile: "")

        expect(result).to be_success
        expect(result.stripe_provider.seller_profile).to be_nil
      end

      it_behaves_like "produces a security log", "integration.updated" do
        before do
          stripe_service.create_or_update(
            organization_id: organization.id,
            secret_key: "new_key",
            code:,
            name:,
            success_redirect_url:
          )
        end
      end
    end

    context "when consent collection changes on an existing provider" do
      let(:stripe_provider) do
        create(:stripe_provider, organization:, code:, name:, secret_key: "secret", require_terms_of_service_consent: false)
      end

      before { stripe_provider }

      it "enqueues a job to expire the connection's payment intents once the change is committed" do
        expect do
          stripe_service.create_or_update(
            id: stripe_provider.id,
            organization_id: organization.id,
            code:,
            name:,
            require_terms_of_service_consent: true
          )
        end.to have_enqueued_job_after_commit(PaymentProviders::Stripe::ExpirePaymentIntentsJob).with(stripe_provider)
      end

      it "does not enqueue the job when the value is unchanged" do
        stripe_service.create_or_update(
          id: stripe_provider.id,
          organization_id: organization.id,
          code:,
          name:,
          require_terms_of_service_consent: false
        )

        expect(PaymentProviders::Stripe::ExpirePaymentIntentsJob).not_to have_been_enqueued
      end
    end

    context "with validation error" do
      it "returns an error result" do
        result = stripe_service.create_or_update(
          organization_id: organization.id,
          secret_key: nil
        )

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:secret_key]).to eq(["value_is_mandatory"])
      end
    end

    context "with a sandbox organization" do
      let_it_be(:sandbox) { create(:organization, :sandbox) }

      def connect(secret_key, code: "code_1")
        described_class.new(membership.user).create_or_update(organization_id: sandbox.id, secret_key:, code:, name:)
      end

      it "refuses a live secret or restricted key" do
        expect(connect("sk_live_123").error.messages).to eq(secret_key: ["sandbox_requires_test_credentials"])
        expect(connect("rk_live_123").error.messages).to eq(secret_key: ["sandbox_requires_test_credentials"])
        expect(sandbox.payment_providers).to be_empty
        expect(PaymentProviders::Stripe::RegisterWebhookJob).not_to have_been_enqueued
      end

      it "refuses a key that does not prove test mode" do
        expect(connect("whsec_123").error.messages).to eq(secret_key: ["sandbox_requires_test_credentials"])
        expect(sandbox.payment_providers).to be_empty
      end

      it "connects a test secret or restricted key" do
        expect(connect("sk_test_123")).to be_success
        expect(connect("rk_test_123", code: "code_2")).to be_success
      end

      it "refuses an update of a live connection, whose key an update cannot change" do
        provider = create(:stripe_provider, organization: sandbox, code:, name:, secret_key: "sk_live_123")

        result = described_class.new(membership.user).create_or_update(id: provider.id, organization_id: sandbox.id, code:, name: "Renamed")

        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("payment_provider_unavailable_in_sandbox")
        expect(provider.reload.name).to eq(name)
      end
    end

    it "connects a live key in production" do
      result = stripe_service.create_or_update(organization_id: organization.id, secret_key: "sk_live_123", code:, name:)

      expect(result).to be_success
      expect(result.stripe_provider.secret_key).to eq("sk_live_123")
    end
  end
end
