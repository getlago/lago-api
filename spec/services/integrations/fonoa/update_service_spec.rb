# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Fonoa::UpdateService do
  include_context "with mocked security logger"

  let(:integration) do
    create(:fonoa_integration, organization:, secrets: {api_key: "old-fonoa-key"}.to_json)
  end
  let(:calculations_url) { %r{\Ahttps://api(-demo)?\.fonoa\.com/tax/v2/calculations\z} }
  let(:check_status) { 200 }

  let_it_be(:organization) { create_default(:organization, premium_integrations: ["fonoa"]) }

  describe "#call" do
    subject(:service_call) { described_class.call(integration:, params: update_args) }

    let(:update_args) do
      {
        name: "Fonoa 1",
        code: "fonoa1",
        api_key: "new-fonoa-key",
        environment: "production",
        lookup_enabled: true
      }
    end

    before do
      integration
      stub_request(:post, calculations_url)
        .to_return(status: check_status, body: {data: {id: "calc_1", result: {items: []}}}.to_json)
    end

    shared_examples "a failure that keeps the stored integration" do |error_class|
      it "returns the error and keeps the stored integration" do
        result = service_call

        expect(result).not_to be_success
        expect(result.error).to be_a(error_class)

        integration.reload
        expect(integration.name).to eq("Fonoa Integration")
        expect(integration.api_key).to eq("old-fonoa-key")
        expect(integration.environment).to eq("test")
      end
    end

    context "with an integration of another type" do
      let(:integration) { create(:anrok_integration, organization:) }

      it "returns a not found error and makes no Fonoa request" do
        result = service_call

        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.message).to eq("integration_not_found")
        expect(a_request(:post, calculations_url)).not_to have_been_made
      end
    end

    context "when the organization does not have the Fonoa premium integration" do
      let(:integration) { create(:fonoa_integration, organization: create(:organization, premium_integrations: [])) }

      it "returns the premium integration missing code and makes no Fonoa request" do
        result = service_call

        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("premium_integration_missing")
        expect(a_request(:post, calculations_url)).not_to have_been_made
      end
    end

    context "with a new API key", :premium do
      it "checks the new key with Fonoa, then saves" do
        result = service_call

        expect(result).to be_success
        expect(result.integration).to eq(integration)
        expect(
          a_request(:post, "https://api.fonoa.com/tax/v2/calculations")
            .with(headers: {"Ocp-Apim-Subscription-Key" => "new-fonoa-key"})
        ).to have_been_made.once

        integration.reload
        expect(integration.name).to eq("Fonoa 1")
        expect(integration.code).to eq("fonoa1")
        expect(integration.api_key).to eq("new-fonoa-key")
        expect(integration.environment).to eq("production")
        expect(integration.lookup_enabled).to be(true)
      end

      it_behaves_like "produces a security log", "integration.updated" do
        before { service_call }
      end

      context "when Fonoa refuses the key" do
        let(:check_status) { 403 }

        it_behaves_like "a failure that keeps the stored integration", BaseService::ValidationFailure

        it "answers invalid_api_key on the API key" do
          expect(service_call.error.messages).to eq(api_key: ["invalid_api_key"])
        end
      end

      context "when Fonoa is unavailable" do
        let(:check_status) { 500 }

        before { stub_const("LagoHttpClient::Client::RETRY_BACKOFF_RANGE", 0.0..0.0) }

        it_behaves_like "a failure that keeps the stored integration", BaseService::ThirdPartyFailure
      end

      context "when another integration of the organization uses the code" do
        before { create(:anrok_integration, organization:, code: "fonoa1") }

        it_behaves_like "a failure that keeps the stored integration", BaseService::ValidationFailure

        it "answers value_already_exist on the code without calling Fonoa" do
          expect(service_call.error.messages).to eq(code: ["value_already_exist"])
          expect(a_request(:post, calculations_url)).not_to have_been_made
          expect(integration.reload.code).to eq("fonoa")
        end
      end

      context "when a concurrent request takes the code" do
        before do
          create(:anrok_integration, organization:, code: "fonoa1")
          # The uniqueness validation ran before the concurrent request committed.
          allow_any_instance_of(ActiveRecord::Validations::UniquenessValidator).to receive(:validate_each) # rubocop:disable RSpec/AnyInstance
        end

        it_behaves_like "a failure that keeps the stored integration", BaseService::ValidationFailure

        it "answers value_already_exist on the code" do
          expect(service_call.error.messages).to eq(code: ["value_already_exist"])
          expect(integration.reload.code).to eq("fonoa")
        end
      end

      context "with an API key that holds a line break" do
        let(:update_args) { super().merge(api_key: "new-fonoa-key\n") }

        it_behaves_like "a failure that keeps the stored integration", BaseService::ValidationFailure

        it "answers invalid_api_key without calling Fonoa" do
          expect(service_call.error.messages).to eq(api_key: ["invalid_api_key"])
          expect(a_request(:post, calculations_url)).not_to have_been_made
        end
      end
    end

    context "without a new API key", :premium do
      let(:update_args) { {name: "Fonoa 1", api_key: "••••••••…key"} }

      it "keeps the stored key and makes no Fonoa request" do
        result = service_call

        expect(result).to be_success
        expect(a_request(:post, calculations_url)).not_to have_been_made
        expect(integration.reload.name).to eq("Fonoa 1")
        expect(integration.api_key).to eq("old-fonoa-key")
      end

      context "when the same key is sent" do
        let(:update_args) { {lookup_enabled: true, api_key: "old-fonoa-key"} }

        it "makes no Fonoa request" do
          expect(service_call).to be_success
          expect(a_request(:post, calculations_url)).not_to have_been_made
          expect(integration.reload.lookup_enabled).to be(true)
        end
      end
    end

    context "with a new environment and the stored key", :premium do
      let(:update_args) { {environment: "production", api_key: "••••••••…key"} }

      it "checks the stored key with Fonoa in the new environment, then saves" do
        result = service_call

        expect(result).to be_success
        expect(
          a_request(:post, "https://api.fonoa.com/tax/v2/calculations")
            .with(headers: {"Ocp-Apim-Subscription-Key" => "old-fonoa-key"})
        ).to have_been_made.once
        expect(integration.reload.environment).to eq("production")
      end

      context "when Fonoa refuses the key" do
        let(:check_status) { 403 }

        it_behaves_like "a failure that keeps the stored integration", BaseService::ValidationFailure
      end
    end

    context "when the same environment is sent", :premium do
      let(:update_args) { {environment: "test", name: "Fonoa 1"} }

      it "makes no Fonoa request" do
        expect(service_call).to be_success
        expect(a_request(:post, calculations_url)).not_to have_been_made
      end
    end

    context "with a validation error", :premium do
      let(:update_args) { {environment: "unknown", api_key: "new-fonoa-key"} }

      it_behaves_like "a failure that keeps the stored integration", BaseService::ValidationFailure

      it "makes no Fonoa request" do
        expect(service_call.error.messages).to eq(environment: ["value_is_invalid"])
        expect(a_request(:post, calculations_url)).not_to have_been_made
      end
    end

    context "with the production environment in a sandbox", :premium do
      let(:sandbox) { create(:organization, :sandbox, production_organization: organization, premium_integrations: ["fonoa"]) }
      let(:integration) { create(:fonoa_integration, organization: sandbox, secrets: {api_key: "old-fonoa-key"}.to_json) }

      it_behaves_like "a failure that keeps the stored integration", BaseService::ValidationFailure

      it "refuses the environment without calling Fonoa" do
        expect(service_call.error.messages).to eq(environment: ["sandbox_requires_test_credentials"])
        expect(a_request(:post, calculations_url)).not_to have_been_made
      end

      context "when the update keeps the test environment" do
        let(:update_args) { {name: "Fonoa 1", lookup_enabled: true} }

        it "saves the integration" do
          expect(service_call).to be_success

          integration.reload
          expect(integration.name).to eq("Fonoa 1")
          expect(integration.lookup_enabled).to be(true)
          expect(integration.environment).to eq("test")
        end
      end

      context "when the organization becomes a sandbox during the check" do
        let(:integration) { create(:fonoa_integration, organization:, secrets: {api_key: "old-fonoa-key"}.to_json) }

        before do
          # The early check reads a production organization, the check under the lock a sandbox.
          allow(integration.organization).to receive(:sandbox?).and_return(false, true)
        end

        it_behaves_like "a failure that keeps the stored integration", BaseService::ValidationFailure

        it "refuses the environment under the lock" do
          expect(service_call.error.messages).to eq(environment: ["sandbox_requires_test_credentials"])
        end
      end
    end
  end
end
