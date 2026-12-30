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
        expect(PaymentProviders::Stripe::RotateKeyWebhookJob).not_to have_been_enqueued
      end

      it "creates nothing for an unknown id sent with a new code" do
        result = stripe_service.create_or_update(
          id: SecureRandom.uuid,
          organization_id: organization.id,
          code: "new_code",
          name:,
          secret_key: "sk_test_new"
        )

        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.error_code).to eq("stripe_provider_not_found")
        expect(organization.stripe_payment_providers.pluck(:id)).to eq([stripe_provider.id])
        expect(PaymentProviders::Stripe::RegisterWebhookJob).not_to have_been_enqueued
        expect(PaymentProviders::Stripe::RotateKeyWebhookJob).not_to have_been_enqueued
      end

      it "finds the provider by an uppercase id" do
        result = stripe_service.create_or_update(id: stripe_provider.id.upcase, organization_id: organization.id, name: "Renamed")

        expect(result).to be_success
        expect(stripe_provider.reload.name).to eq("Renamed")
      end

      it "leaves the provider of the code unchanged for an unknown id" do
        result = stripe_service.create_or_update(id: SecureRandom.uuid, organization_id: organization.id, code:, secret_key: "sk_test_new")

        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(stripe_provider.reload.secret_key).to eq("secret")
        expect(PaymentProviders::Stripe::RegisterWebhookJob).not_to have_been_enqueued
        expect(PaymentProviders::Stripe::RotateKeyWebhookJob).not_to have_been_enqueued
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

    context "when the secret key is rotated on an existing provider" do
      let(:stripe_provider) do
        create(:stripe_provider, organization:, code:, name:, webhook_id: "we_123456", secret_key: "sk_test_old")
      end
      let(:customer) { create(:customer, organization:, payment_provider: "stripe", payment_provider_code: code) }
      let(:stripe_customer) { create(:stripe_customer, payment_provider: stripe_provider, customer:, provider_customer_id: "cus_123") }

      before { stripe_customer }

      def update(**args)
        stripe_service.create_or_update(id: stripe_provider.id, organization_id: organization.id, **args)
      end

      it "stores the new key on the same provider and keeps the customer links" do
        result = update(secret_key: "sk_test_new")

        expect(result).to be_success
        expect(result.stripe_provider.id).to eq(stripe_provider.id)
        expect(stripe_provider.reload.secret_key).to eq("sk_test_new")
        expect(customer.reload.payment_provider_code).to eq(code)
        expect(stripe_customer.reload).to have_attributes(payment_provider_id: stripe_provider.id, provider_customer_id: "cus_123")
      end

      it "hands the webhook endpoint to the key rotation job once the key is committed" do
        expect { update(secret_key: "sk_test_new") }
          .to have_enqueued_job_after_commit(PaymentProviders::Stripe::RotateKeyWebhookJob).with(stripe_provider)

        expect(PaymentProviders::Stripe::RegisterWebhookJob).not_to have_been_enqueued
        expect(PaymentProviders::Stripe::RefreshWebhookJob).not_to have_been_enqueued
      end

      it "hands the webhook endpoint to the key rotation job only when the code changes too" do
        expect { update(secret_key: "sk_test_new", code: "code_2") }
          .to have_enqueued_job_after_commit(PaymentProviders::Stripe::RotateKeyWebhookJob).with(stripe_provider)

        expect(PaymentProviders::Stripe::RefreshWebhookJob).not_to have_been_enqueued
        expect(stripe_provider.reload).to have_attributes(secret_key: "sk_test_new", code: "code_2")
        expect(customer.reload.payment_provider_code).to eq("code_2")
      end

      it "keeps the stored key when no key is sent" do
        expect(update(name: "Renamed")).to be_success

        expect(stripe_provider.reload).to have_attributes(secret_key: "sk_test_old", name: "Renamed")
        expect(PaymentProviders::Stripe::RotateKeyWebhookJob).not_to have_been_enqueued
      end

      it "ignores a masked key" do
        expect(update(secret_key: "#{Types::ObfuscatedStringType::PREFIX}old")).to be_success

        expect(stripe_provider.reload.secret_key).to eq("sk_test_old")
        expect(PaymentProviders::Stripe::RotateKeyWebhookJob).not_to have_been_enqueued
      end

      it "does not register a webhook endpoint when the stored key is sent again" do
        expect(update(secret_key: "sk_test_old")).to be_success

        expect(stripe_provider.reload.secret_key).to eq("sk_test_old")
        expect(PaymentProviders::Stripe::RotateKeyWebhookJob).not_to have_been_enqueued
      end

      it "refuses an empty key and keeps the stored one" do
        result = update(secret_key: "")

        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages).to eq(secret_key: ["value_is_mandatory"])
        expect(stripe_provider.reload.secret_key).to eq("sk_test_old")
        expect(PaymentProviders::Stripe::RotateKeyWebhookJob).not_to have_been_enqueued
      end

      it "refreshes the webhook endpoint when only the code changes" do
        expect { update(code: "code_2") }
          .to have_enqueued_job_after_commit(PaymentProviders::Stripe::RefreshWebhookJob).with(stripe_provider)

        expect(PaymentProviders::Stripe::RegisterWebhookJob).not_to have_been_enqueued
        expect(PaymentProviders::Stripe::RotateKeyWebhookJob).not_to have_been_enqueued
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

    context "when invoice in Stripe is sent on create" do
      subject(:result) do
        stripe_service.create_or_update(organization_id: organization.id, secret_key:, code:, name:, invoice_in_stripe:)
      end

      let(:invoice_in_stripe) { "true" }

      context "with the product catalog" do
        let(:organization) { create(:organization, feature_flags: ["product_catalog"]) }

        it "stores the option and leaves the webhook endpoint to the register job" do
          expect(result.stripe_provider.invoice_in_stripe).to be(true)
          expect(PaymentProviders::Stripe::RegisterWebhookJob).to have_been_enqueued.with(result.stripe_provider)
          expect(PaymentProviders::Stripe::RefreshWebhookJob).not_to have_been_enqueued
        end
      end

      context "without the product catalog" do
        it "refuses to turn the option on and creates no provider" do
          expect { result }.not_to change(PaymentProviders::StripeProvider, :count)

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ForbiddenFailure)
          expect(result.error.code).to eq("feature_unavailable")
          expect(PaymentProviders::Stripe::RegisterWebhookJob).not_to have_been_enqueued
        end

        context "when the option is sent off" do
          let(:invoice_in_stripe) { false }

          it "creates the provider with the option off" do
            expect(result).to be_success
            expect(result.stripe_provider.invoice_in_stripe).to be(false)
          end
        end
      end
    end

    context "when a connection is created with invoice in Stripe" do
      let(:organization) { create(:organization, feature_flags: ["product_catalog"]) }

      it "creates its invoicing integration" do
        result = stripe_service.create_or_update(organization_id: organization.id, secret_key:, code:, name:, invoice_in_stripe: true)

        expect(Integrations::StripeInvoicingIntegration.sole).to have_attributes(
          organization_id: organization.id,
          code: "stripe-invoicing-#{result.stripe_provider.id}",
          name:,
          payment_provider_id: result.stripe_provider.id
        )
      end
    end

    it "creates no invoicing integration for a connection created without invoice in Stripe" do
      expect(stripe_service.create_or_update(organization_id: organization.id, secret_key:, code:, name:)).to be_success

      expect(Integrations::StripeInvoicingIntegration.count).to eq(0)
    end

    context "with the invoicing integration of an existing provider" do
      let(:organization) { create(:organization, feature_flags: ["product_catalog"]) }
      let(:stripe_provider) { create(:stripe_provider, organization:, code:, name:, webhook_id: "we_123456") }
      let(:other_connection) { create(:stripe_provider, organization:) }
      let(:other_integration) { create(:stripe_invoicing_integration, organization:, stripe_provider: other_connection) }

      before do
        stripe_provider
        other_integration
      end

      def update(**args)
        stripe_service.create_or_update(id: stripe_provider.id, organization_id: organization.id, **args)
      end

      it "creates it once when the option is turned on" do
        expect(update(invoice_in_stripe: true)).to be_success
        expect(update(invoice_in_stripe: true)).to be_success
        expect(update(supports_3ds: true)).to be_success

        expect(Integrations::StripeInvoicingIntegration.where.not(id: other_integration.id).sole).to have_attributes(
          organization_id: organization.id,
          code: "stripe-invoicing-#{stripe_provider.id}",
          name:,
          payment_provider_id: stripe_provider.id
        )
      end

      it "does not create it while the option is off" do
        expect(update(name: "Renamed")).to be_success
        expect(update(invoice_in_stripe: false)).to be_success

        expect(Integrations::StripeInvoicingIntegration.all).to eq([other_integration])
      end

      context "when the option is already on and the connection has no row" do
        let(:stripe_provider) { create(:stripe_provider, organization:, code:, name:, webhook_id: "we_123456", invoice_in_stripe: true) }

        it "creates it on a save that does not send the option" do
          expect(update(supports_3ds: true)).to be_success

          expect(stripe_provider.invoicing_integration).to have_attributes(code: "stripe-invoicing-#{stripe_provider.id}", name:)
        end
      end

      context "when the option is on" do
        let(:stripe_provider) { create(:stripe_provider, organization:, code:, name:, webhook_id: "we_123456", invoice_in_stripe: true) }
        let(:integration) { create(:stripe_invoicing_integration, organization:, stripe_provider:) }
        let(:mapping) { create(:stripe_mapping, integration:) }

        before { mapping }

        it "keeps it and its mappings when the option is turned off" do
          expect(update(invoice_in_stripe: false)).to be_success

          expect(stripe_provider.reload.invoicing_integration).to eq(integration)
          expect(integration.integration_mappings).to eq([mapping])
        end

        it "finds it with its mappings when the option is turned on again" do
          expect(update(invoice_in_stripe: false)).to be_success

          expect(update(invoice_in_stripe: true)).to be_success
          expect(Integrations::StripeInvoicingIntegration.all).to match_array([integration, other_integration])
          expect(integration.integration_mappings).to eq([mapping])
        end
      end
    end

    context "when invoice in Stripe changes on an existing provider" do
      let(:organization) { create(:organization, feature_flags: ["product_catalog"]) }
      let(:stripe_provider) do
        create(:stripe_provider, organization:, code:, name:, webhook_id: "we_123456", secret_key: "sk_test_old")
      end

      before { stripe_provider }

      def update(**args)
        stripe_service.create_or_update(id: stripe_provider.id, organization_id: organization.id, **args)
      end

      it "stores the option with the same casting as on create" do
        expect(update(invoice_in_stripe: "true")).to be_success
        expect(stripe_provider.reload.invoice_in_stripe).to be(true)

        expect(update(invoice_in_stripe: false)).to be_success
        expect(stripe_provider.reload.invoice_in_stripe).to be(false)
      end

      it "refreshes the webhook endpoint once the change is committed" do
        expect { update(invoice_in_stripe: true) }
          .to have_enqueued_job_after_commit(PaymentProviders::Stripe::RefreshWebhookJob).with(stripe_provider)
      end

      it "refreshes the webhook endpoint again when the value is sent unchanged" do
        expect { update(invoice_in_stripe: false) }
          .to have_enqueued_job_after_commit(PaymentProviders::Stripe::RefreshWebhookJob).with(stripe_provider)
      end

      it "does not refresh the webhook endpoint when the option is not sent" do
        expect(update(name: "Renamed")).to be_success

        expect(PaymentProviders::Stripe::RefreshWebhookJob).not_to have_been_enqueued
      end

      it "leaves the webhook endpoint to the key rotation job when the key changes too" do
        expect { update(invoice_in_stripe: true, secret_key: "sk_test_new") }
          .to have_enqueued_job_after_commit(PaymentProviders::Stripe::RotateKeyWebhookJob).with(stripe_provider)

        expect(PaymentProviders::Stripe::RefreshWebhookJob).not_to have_been_enqueued
        expect(stripe_provider.reload.invoice_in_stripe).to be(true)
      end

      context "when the provider invoices in Stripe" do
        let(:stripe_provider) do
          create(:stripe_provider, organization:, code:, name:, webhook_id: "we_123456", secret_key: "sk_test_old", invoice_in_stripe: true)
        end

        it "turns the option off from a string and refreshes the webhook endpoint" do
          expect { update(invoice_in_stripe: "false") }
            .to have_enqueued_job_after_commit(PaymentProviders::Stripe::RefreshWebhookJob).with(stripe_provider)

          expect(stripe_provider.reload.invoice_in_stripe).to be(false)
        end
      end

      it "refreshes the webhook endpoint once when the code changes too" do
        expect { update(invoice_in_stripe: true, code: "code_2") }
          .to have_enqueued_job(PaymentProviders::Stripe::RefreshWebhookJob).with(stripe_provider).exactly(:once)

        expect(stripe_provider.reload).to have_attributes(invoice_in_stripe: true, code: "code_2")
      end

      context "without the product catalog" do
        let(:organization) { create(:organization) }

        it "refuses to turn the option on and changes nothing" do
          result = update(invoice_in_stripe: "true", name: "Renamed")

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ForbiddenFailure)
          expect(result.error.code).to eq("feature_unavailable")
          expect(stripe_provider.reload).to have_attributes(invoice_in_stripe: false, name:)
          expect(PaymentProviders::Stripe::RefreshWebhookJob).not_to have_been_enqueued
          expect(Integrations::StripeInvoicingIntegration.count).to eq(0)
        end

        it "accepts the option sent off, as a form that hides it does" do
          expect(update(invoice_in_stripe: false, name: "Renamed")).to be_success
          expect(stripe_provider.reload).to have_attributes(invoice_in_stripe: false, name: "Renamed")
        end

        context "when the provider already invoices in Stripe" do
          let(:stripe_provider) do
            create(:stripe_provider, organization:, code:, name:, webhook_id: "we_123456", secret_key: "sk_test_old", invoice_in_stripe: true)
          end

          it "accepts the option sent on again and keeps it" do
            expect(update(invoice_in_stripe: true, name: "Renamed")).to be_success
            expect(stripe_provider.reload).to have_attributes(invoice_in_stripe: true, name: "Renamed")
          end

          it "turns the option off" do
            expect(update(invoice_in_stripe: false)).to be_success
            expect(stripe_provider.reload.invoice_in_stripe).to be(false)
          end
        end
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
        expect(PaymentProviders::Stripe::RotateKeyWebhookJob).not_to have_been_enqueued
      end

      it "refuses a key that does not prove test mode" do
        expect(connect("whsec_123").error.messages).to eq(secret_key: ["sandbox_requires_test_credentials"])
        expect(sandbox.payment_providers).to be_empty
      end

      it "connects a test secret or restricted key" do
        expect(connect("sk_test_123")).to be_success
        expect(connect("rk_test_123", code: "code_2")).to be_success
      end

      it "refuses an update of a connection whose stored key is live" do
        provider = create(:stripe_provider, organization: sandbox, code:, name:, secret_key: "sk_live_123")

        result = described_class.new(membership.user).create_or_update(id: provider.id, organization_id: sandbox.id, code:, name: "Renamed")

        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages).to eq(secret_key: ["sandbox_requires_test_credentials"])
        expect(provider.reload.name).to eq(name)
      end

      it "refuses a connection by code whose stored key is live, as no key sent there replaces it" do
        provider = create(:stripe_provider, organization: sandbox, code:, name:, secret_key: "sk_live_123")

        result = connect("sk_test_456")

        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("payment_provider_unavailable_in_sandbox")
        expect(provider.reload.secret_key).to eq("sk_live_123")
      end

      it "saves a test key sent to a connection whose stored key is live" do
        provider = create(:stripe_provider, organization: sandbox, code:, name:, secret_key: "sk_live_123")

        expect do
          result = described_class.new(membership.user).create_or_update(id: provider.id, organization_id: sandbox.id, secret_key: "sk_test_456")
          expect(result).to be_success
        end.to have_enqueued_job_after_commit(PaymentProviders::Stripe::RotateKeyWebhookJob).with(provider)

        expect(provider.reload.secret_key).to eq("sk_test_456")
      end

      it "refuses a live key sent to a connection whose stored key is a test key" do
        provider = create(:stripe_provider, organization: sandbox, code:, name:, secret_key: "sk_test_123")

        result = described_class.new(membership.user).create_or_update(id: provider.id, organization_id: sandbox.id, secret_key: "sk_live_456")

        expect(result.error.messages).to eq(secret_key: ["sandbox_requires_test_credentials"])
        expect(provider.reload.secret_key).to eq("sk_test_123")
        expect(PaymentProviders::Stripe::RegisterWebhookJob).not_to have_been_enqueued
        expect(PaymentProviders::Stripe::RotateKeyWebhookJob).not_to have_been_enqueued
      end
    end

    it "connects a live key in production" do
      result = stripe_service.create_or_update(organization_id: organization.id, secret_key: "sk_live_123", code:, name:)

      expect(result).to be_success
      expect(result.stripe_provider.secret_key).to eq("sk_live_123")
    end
  end
end
