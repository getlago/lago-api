# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::CheckoutComService do
  subject(:checkout_com_service) { described_class.new }

  include_context "with mocked security logger"

  let_it_be(:organization) { create(:organization) }

  describe "#create_or_update" do
    let(:args) do
      {
        organization:,
        code: "checkout_com_1",
        name: "Checkout.com Provider",
        secret_key: "sk_sbox_test_secret_key",
        webhook_secret: "webhook_signing_secret",
        api_prefix: "abcd1234",
        processing_channel_id: "pc_#{"a" * 26}",
        success_redirect_url: "https://example.com/success"
      }
    end

    context "when creating a new provider" do
      it "creates a new checkout.com provider" do
        result = checkout_com_service.create_or_update(**args)

        expect(result).to be_success
        expect(result.checkout_com_provider).to be_a(PaymentProviders::CheckoutComProvider)
        expect(result.checkout_com_provider.organization_id).to eq(organization.id)
        expect(result.checkout_com_provider.code).to eq("checkout_com_1")
        expect(result.checkout_com_provider.secret_key).to eq("sk_sbox_test_secret_key")
        expect(result.checkout_com_provider.webhook_secret).to eq("webhook_signing_secret")
        expect(result.checkout_com_provider.api_prefix).to eq("abcd1234")
        expect(result.checkout_com_provider.processing_channel_id).to eq("pc_#{"a" * 26}")
      end

      it_behaves_like "produces a security log", "integration.created" do
        before { checkout_com_service.create_or_update(**args) }
      end
    end

    context "when updating an existing provider" do
      let(:existing_provider) do
        create(:checkout_com_provider, organization:, code: "checkout_com_1", name: "Old Name")
      end

      before { existing_provider }

      it "updates the existing provider" do
        result = checkout_com_service.create_or_update(**args)

        expect(result).to be_success
        expect(result.checkout_com_provider.id).to eq(existing_provider.id)
        expect(result.checkout_com_provider.name).to eq("Checkout.com Provider")
      end

      it "does not overwrite secrets with their obfuscated form" do
        result = checkout_com_service.create_or_update(
          **args.merge(secret_key: "#{"•" * 8}…key", webhook_secret: "#{"•" * 8}…ret")
        )

        expect(result).to be_success
        expect(result.checkout_com_provider.secret_key).to eq(existing_provider.secret_key)
        expect(result.checkout_com_provider.webhook_secret).to eq(existing_provider.webhook_secret)
      end
    end

    context "when the organization is a sandbox" do
      let(:organization) { create(:organization, :sandbox) }

      it "refuses live credentials" do
        result = checkout_com_service.create_or_update(**args.merge(secret_key: "sk_live_secret_key"))

        expect(result).not_to be_success
        expect(result.error.messages).to eq(secret_key: ["sandbox_requires_test_credentials"])
      end

      it "accepts sandbox credentials" do
        result = checkout_com_service.create_or_update(**args)

        expect(result).to be_success
      end
    end

    context "when updating with an unknown id" do
      it "returns a not found failure instead of creating a provider" do
        result = checkout_com_service.create_or_update(**args.merge(id: SecureRandom.uuid))

        expect(result).not_to be_success
        expect(PaymentProviders::CheckoutComProvider.where(organization:)).to be_empty
      end
    end
  end
end
