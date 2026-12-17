# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::AdyenService do
  subject(:adyen_service) { described_class.new(membership.user) }

  include_context "with mocked security logger"

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:membership) { create(:membership) }
  let(:api_key) { "test_api_key_1" }
  let(:code) { "code_1" }
  let(:name) { "Name 1" }
  let(:merchant_account) { "LagoMerchant" }
  let(:success_redirect_url) { Faker::Internet.url }

  describe ".create_or_update" do
    it "creates an adyen provider" do
      expect do
        adyen_service.create_or_update(organization:, api_key:, code:, name:, merchant_account:, success_redirect_url:)
      end.to change(PaymentProviders::AdyenProvider, :count).by(1)
    end

    it_behaves_like "produces a security log", "integration.created" do
      before { adyen_service.create_or_update(organization:, api_key:, code:, name:, merchant_account:, success_redirect_url:) }
    end

    context "when code was changed" do
      let(:new_code) { "updated_code_1" }
      let(:adyen_customer) { create(:adyen_customer, payment_provider:, customer:) }
      let(:customer) { create(:customer, organization:) }

      let(:payment_provider) do
        create(
          :adyen_provider,
          organization:,
          code:,
          name:,
          api_key: "secret"
        )
      end

      before { adyen_customer }

      it "updates payment provider codes of all customers" do
        freeze_time do
          result = adyen_service.create_or_update(
            id: payment_provider.id,
            organization:,
            code: new_code,
            name:,
            api_key: "secret"
          )

          expect(result).to be_success
          expect(result.adyen_provider.customers.first).to have_attributes(payment_provider_code: new_code, updated_at: Time.current)
        end
      end
    end

    context "when organization already has an adyen provider" do
      let(:adyen_provider) do
        create(:adyen_provider, organization:, api_key: "api_key_789", code:)
      end

      before { adyen_provider }

      it "updates the existing provider" do
        result = adyen_service.create_or_update(
          organization:,
          api_key:,
          code:,
          name:,
          success_redirect_url:
        )

        expect(result).to be_success

        expect(result.adyen_provider.id).to eq(adyen_provider.id)
        expect(result.adyen_provider.api_key).to eq("test_api_key_1")
        expect(result.adyen_provider.code).to eq(code)
        expect(result.adyen_provider.name).to eq(name)
        expect(result.adyen_provider.success_redirect_url).to eq(success_redirect_url)
      end

      it "keeps the keys when the masked values are sent back" do
        adyen_provider.update!(hmac_key: "hmac_key_123")

        result = adyen_service.create_or_update(
          organization:,
          code:,
          api_key: "••••••••…789",
          hmac_key: "••••••••…123"
        )

        expect(result).to be_success
        expect(result.adyen_provider.reload.api_key).to eq("api_key_789")
        expect(result.adyen_provider.hmac_key).to eq("hmac_key_123")
      end

      it "replaces the credentials found by id" do
        result = adyen_service.create_or_update(
          id: adyen_provider.id,
          organization:,
          api_key: "new_api_key",
          hmac_key: "new_hmac_key",
          live_prefix: "new-prefix",
          merchant_account: "NewMerchant"
        )

        expect(result).to be_success
        expect(result.adyen_provider.id).to eq(adyen_provider.id)
        expect(adyen_provider.reload).to have_attributes(
          api_key: "new_api_key",
          code:,
          hmac_key: "new_hmac_key",
          live_prefix: "new-prefix",
          merchant_account: "NewMerchant"
        )
      end

      it "creates nothing for an unknown id sent with a new code" do
        result = adyen_service.create_or_update(
          id: SecureRandom.uuid,
          organization:,
          code: "new_code",
          api_key: "new_api_key",
          merchant_account: "NewMerchant"
        )

        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.error_code).to eq("adyen_provider_not_found")
        expect(organization.adyen_payment_providers.pluck(:id)).to eq([adyen_provider.id])
      end

      it "leaves the provider of the code unchanged for an unknown id" do
        result = adyen_service.create_or_update(id: SecureRandom.uuid, organization:, code:, api_key: "new_api_key")

        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(adyen_provider.reload.api_key).to eq("api_key_789")
      end

      it "keeps the stored keys when masked values come with new settings" do
        adyen_provider.update!(hmac_key: "hmac_key_123")

        result = adyen_service.create_or_update(
          id: adyen_provider.id,
          organization:,
          api_key: "#{Types::ObfuscatedStringType::PREFIX}789",
          hmac_key: "#{Types::ObfuscatedStringType::PREFIX}123",
          merchant_account: "NewMerchant"
        )

        expect(result).to be_success
        expect(adyen_provider.reload).to have_attributes(
          api_key: "api_key_789",
          hmac_key: "hmac_key_123",
          merchant_account: "NewMerchant"
        )
      end

      it "keeps the stored hmac key when a blank one is sent" do
        adyen_provider.update!(hmac_key: "hmac_key_123")

        result = adyen_service.create_or_update(id: adyen_provider.id, organization:, hmac_key: "", name: "Renamed")

        expect(result).to be_success
        expect(adyen_provider.reload).to have_attributes(hmac_key: "hmac_key_123", name: "Renamed")
      end

      it_behaves_like "produces a security log", "integration.updated" do
        before do
          adyen_service.create_or_update(
            organization:,
            api_key:,
            code:,
            name:,
            success_redirect_url:
          )
        end
      end
    end

    context "with validation error" do
      let(:token) { nil }

      it "returns an error result" do
        result = adyen_service.create_or_update(
          organization:,
          api_key: nil,
          merchant_account: nil
        )

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:api_key]).to eq(["value_is_mandatory"])
        expect(result.error.messages[:merchant_account]).to eq(["value_is_mandatory"])
      end
    end

    context "with a sandbox organization" do
      let_it_be(:sandbox) { create(:organization, :sandbox) }

      before { allow(Rails.env).to receive(:production?).and_return(true) }

      it "refuses a live prefix" do
        result = adyen_service.create_or_update(organization: sandbox, api_key:, code:, name:, merchant_account:, live_prefix: "abc123")

        expect(result.error.messages).to eq(live_prefix: ["sandbox_requires_test_credentials"])
        expect(sandbox.payment_providers).to be_empty
      end

      it "refuses an update of a test provider to a live prefix" do
        provider = create(:adyen_provider, organization: sandbox, code:, live_prefix: nil)

        result = adyen_service.create_or_update(organization: sandbox, code:, name:, live_prefix: "abc123")

        expect(result.error.messages).to eq(live_prefix: ["sandbox_requires_test_credentials"])
        expect(provider.reload.live_prefix).to be_nil
      end

      it "connects the test environment" do
        result = adyen_service.create_or_update(organization: sandbox, api_key:, code:, name:, merchant_account:)

        expect(result).to be_success
      end

      context "when Lago does not run in production" do
        before { allow(Rails.env).to receive(:production?).and_return(false) }

        it "connects a live prefix, as Adyen calls reach its test environment" do
          result = adyen_service.create_or_update(organization: sandbox, api_key:, code:, name:, merchant_account:, live_prefix: "abc123")

          expect(result).to be_success
        end
      end
    end

    it "connects a live prefix in production" do
      result = adyen_service.create_or_update(organization:, api_key:, code:, name:, merchant_account:, live_prefix: "abc123")

      expect(result).to be_success
      expect(result.adyen_provider.live_prefix).to eq("abc123")
    end
  end
end
