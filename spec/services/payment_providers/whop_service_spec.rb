# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::WhopService do
  subject(:whop_service) { described_class.new }

  include_context "with mocked security logger"

  let_it_be(:organization) { create(:organization) }

  describe "#create_or_update" do
    let(:args) do
      {
        organization:,
        code: "whop_1",
        name: "Whop",
        api_key: "apik_test",
        account_id: "biz_Lago1234567890",
        success_redirect_url: "https://example.com/success"
      }
    end

    context "when creating a new provider" do
      it "creates the provider and registers its webhook" do
        result = whop_service.create_or_update(**args)

        expect(result).to be_success
        expect(result.whop_provider).to have_attributes(
          organization_id: organization.id,
          code: "whop_1",
          name: "Whop",
          api_key: "apik_test",
          account_id: "biz_Lago1234567890",
          success_redirect_url: "https://example.com/success",
          sandbox?: false
        )
        expect(PaymentProviders::Whop::RegisterWebhookJob).to have_been_enqueued.with(result.whop_provider, kind_of(String))
      end

      it "keeps the sandbox choice" do
        result = whop_service.create_or_update(**args, sandbox: true)

        expect(result.whop_provider).to be_sandbox
      end

      context "when the account id is invalid" do
        it "returns a validation failure" do
          result = whop_service.create_or_update(**args, account_id: "user_123")

          expect(result).not_to be_success
          expect(result.error.messages[:account_id]).to be_present
        end
      end
    end

    context "when updating an existing provider" do
      let!(:existing_provider) do
        create(:whop_provider, organization:, code: "whop_1", api_key: "apik_old", account_id: "biz_Old1234567890")
      end

      it "updates the name and redirect url, keeps the credentials and registers the webhook again" do
        result = whop_service.create_or_update(**args.except(:api_key), id: existing_provider.id, name: "Renamed")

        expect(result).to be_success
        expect(result.whop_provider).to have_attributes(
          id: existing_provider.id,
          name: "Renamed",
          api_key: "apik_old",
          account_id: "biz_Old1234567890",
          success_redirect_url: "https://example.com/success"
        )
        expect(PaymentProviders::Whop::RegisterWebhookJob).to have_been_enqueued.with(existing_provider, kind_of(String))
      end

      context "when a new API key is sent" do
        it "replaces the key and keeps the account" do
          result = whop_service.create_or_update(organization:, id: existing_provider.id, api_key: "apik_new")

          expect(result).to be_success
          expect(existing_provider.reload).to have_attributes(api_key: "apik_new", account_id: "biz_Old1234567890")
        end

        it "ignores the masked key the form displayed" do
          whop_service.create_or_update(organization:, id: existing_provider.id, api_key: "#{Types::ObfuscatedStringType::PREFIX}old")

          expect(existing_provider.reload.api_key).to eq("apik_old")
        end

        ["", "#{Types::ObfuscatedStringType::PREFIX}oldapik_new"].each do |invalid_key|
          it "refuses #{invalid_key.inspect}" do
            result = whop_service.create_or_update(organization:, id: existing_provider.id, api_key: invalid_key)

            expect(result.error.messages[:api_key]).to be_present
            expect(existing_provider.reload.api_key).to eq("apik_old")
          end
        end

        it "keeps the stored key when a create reuses the code" do
          whop_service.create_or_update(**args)

          expect(existing_provider.reload.api_key).to eq("apik_old")
        end
      end

      context "when the code changes" do
        let(:customer) { create(:customer, organization:, payment_provider: "whop", payment_provider_code: "whop_1") }

        before { create(:whop_customer, customer:, payment_provider: existing_provider) }

        it "moves the customers to the new code and registers a webhook for it" do
          result = whop_service.create_or_update(**args, id: existing_provider.id, code: "whop_2")

          expect(result).to be_success
          expect(customer.reload.payment_provider_code).to eq("whop_2")
          expect(PaymentProviders::Whop::RegisterWebhookJob).to have_been_enqueued.with(existing_provider, kind_of(String))
        end
      end

      context "when the id is unknown" do
        it "returns a not found failure" do
          result = whop_service.create_or_update(**args, id: SecureRandom.uuid)

          expect(result.error).to be_a(BaseService::NotFoundFailure)
        end
      end
    end

    context "with a sandbox organization" do
      let_it_be(:sandbox_organization) { create(:organization, :sandbox) }

      it "refuses a production connection" do
        result = whop_service.create_or_update(**args, organization: sandbox_organization)

        expect(result.error.messages).to eq(api_key: ["sandbox_requires_test_credentials"])
        expect(sandbox_organization.payment_providers).to be_empty
      end

      it "updates a sandbox connection" do
        provider = create(:whop_provider, organization: sandbox_organization, code: "whop_1", sandbox: true)

        result = whop_service.create_or_update(**args, organization: sandbox_organization, id: provider.id, name: "Renamed")

        expect(result).to be_success
        expect(provider.reload.name).to eq("Renamed")
      end

      it "refuses an update of a production connection, which no key change can fix" do
        provider = create(:whop_provider, organization: sandbox_organization, code: "whop_1", sandbox: false)

        result = whop_service.create_or_update(**args, organization: sandbox_organization, id: provider.id, name: "Renamed")

        expect(result.error.code).to eq("payment_provider_unavailable_in_sandbox")
        expect(provider.reload.name).to eq("Whop")
      end

      it "accepts a sandbox connection" do
        result = whop_service.create_or_update(**args, organization: sandbox_organization, sandbox: true)

        expect(result).to be_success
      end
    end
  end
end
