# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Fonoa::CreateService do
  include_context "with mocked security logger"

  let(:service) { described_class.new(membership.user) }

  let_it_be(:membership) { create(:membership) }
  let_it_be(:organization) { create_default(:organization) }

  describe "#call" do
    subject(:service_call) { service.call(**create_args) }

    let(:url) { "https://codes.example.com/fonoa.csv" }
    let(:env_url) { url }
    let(:body) { "code,label\nFR-1, Standard \nFR-2,Reduced\n" }
    let(:environment) { "test" }

    let(:create_args) do
      {
        name: "Fonoa 1",
        code: "fonoa1",
        organization_id: organization.id,
        api_key: "123456789",
        environment:,
        lookup_enabled: true
      }
    end

    before do
      stub_const("ENV", ENV.to_h.merge("LAGO_FONOA_TAX_CODES_URL" => env_url))
      stub_request(:get, url).to_return(status: 200, body:)
    end

    shared_examples "a failure that saves nothing" do |error_class|
      it "returns the error and saves nothing" do
        result = service_call

        expect(result).not_to be_success
        expect(result.error).to be_a(error_class)
        expect(Integrations::FonoaIntegration.count).to eq(0)
        expect(IntegrationItem.count).to eq(0)
      end
    end

    shared_examples "a download failure" do
      it_behaves_like "a failure that saves nothing", BaseService::ThirdPartyFailure

      it "reports a download error without the URL" do
        error = service_call.error

        expect(error.error_code).to eq("tax_codes_download_failed")
        expect(error.error_message).not_to include("codes.example.com")
        expect(error.message).not_to include("codes.example.com")
      end
    end

    shared_examples "an invalid file" do
      it_behaves_like "a failure that saves nothing", BaseService::ThirdPartyFailure

      it "reports an invalid file without the URL" do
        error = service_call.error

        expect(error.error_code).to eq("tax_codes_file_invalid")
        expect(error.error_message).not_to include("codes.example.com")
      end
    end

    context "without premium license" do
      it_behaves_like "a failure that saves nothing", BaseService::ForbiddenFailure
    end

    context "with premium license", :premium do
      context "with a valid file" do
        it "creates the integration" do
          expect { service_call }.to change(Integrations::FonoaIntegration, :count).by(1)

          integration = Integrations::FonoaIntegration.order(:created_at).last
          expect(integration.name).to eq("Fonoa 1")
          expect(integration.code).to eq("fonoa1")
          expect(integration.api_key).to eq("123456789")
          expect(integration.environment).to eq("test")
          expect(integration.lookup_enabled).to be(true)
        end

        it "stores one tax item per row" do
          result = service_call

          items = result.integration.integration_items.where(item_type: :tax)
          expect(items.pluck(:external_id, :external_name)).to match_array([%w[FR-1 Standard], %w[FR-2 Reduced]])
          expect(items.pluck(:organization_id).uniq).to eq([organization.id])
        end

        it "returns an integration in result object" do
          expect(service_call.integration).to be_a(Integrations::FonoaIntegration)
        end

        it_behaves_like "produces a security log", "integration.created" do
          before { service_call }
        end

        context "with a byte order mark" do
          let(:body) { "﻿code,label\nFR-1,Standard\n" }

          it "reads the file" do
            result = service_call

            expect(result).to be_success
            expect(IntegrationItem.pluck(:external_id, :external_name)).to eq([%w[FR-1 Standard]])
          end
        end
      end

      context "when the URL variable is unset" do
        let(:env_url) { nil }

        it_behaves_like "a failure that saves nothing", BaseService::ForbiddenFailure

        it "returns the not configured code" do
          expect(service_call.error.code).to eq("fonoa_tax_codes_not_configured")
        end
      end

      context "when the URL variable is blank" do
        let(:env_url) { "" }

        it_behaves_like "a failure that saves nothing", BaseService::ForbiddenFailure

        it "returns the not configured code" do
          expect(service_call.error.code).to eq("fonoa_tax_codes_not_configured")
        end
      end

      context "when the download answers 404" do
        before { stub_request(:get, url).to_return(status: 404, body: "not found") }

        it_behaves_like "a download failure"

        it "names the status" do
          expect(service_call.error.error_message).to eq("HTTP 404")
        end
      end

      context "when the download times out" do
        before { stub_request(:get, url).to_timeout }

        it_behaves_like "a download failure"
      end

      context "when the connection is refused" do
        before { stub_request(:get, url).to_raise(Errno::ECONNREFUSED) }

        it_behaves_like "a download failure"
      end

      context "when the file has no headers" do
        let(:body) { "" }

        it_behaves_like "an invalid file"
      end

      context "when a header is missing" do
        let(:body) { "code,name\nFR-1,Standard\n" }

        it_behaves_like "an invalid file"
      end

      context "when the file has no rows" do
        let(:body) { "code,label\n" }

        it_behaves_like "an invalid file"
      end

      context "when a row has no code" do
        let(:body) { "code,label\nFR-1,Standard\n  ,Reduced\n" }

        it_behaves_like "an invalid file"
      end

      context "when a code is duplicated" do
        let(:body) { "code,label\nFR-1,Standard\n FR-1 ,Reduced\n" }

        it_behaves_like "an invalid file"
      end

      context "when the CSV is malformed" do
        let(:body) { "code,label\n\"FR-1,Standard\n" }

        it_behaves_like "an invalid file"
      end

      context "with a validation error" do
        let(:environment) { "unknown" }

        it_behaves_like "a failure that saves nothing", BaseService::ValidationFailure
      end

      context "with the production environment" do
        let(:environment) { "production" }

        it "creates the integration in a production organization" do
          result = service_call

          expect(result).to be_success
          expect(result.integration.environment).to eq("production")
        end

        context "when the organization is a sandbox" do
          let(:sandbox) { create(:organization, :sandbox, production_organization: organization) }
          let(:create_args) { super().merge(organization_id: sandbox.id) }

          it_behaves_like "a failure that saves nothing", BaseService::ValidationFailure

          it "refuses the environment" do
            expect(service_call.error.messages).to eq(environment: ["sandbox_requires_test_credentials"])
          end
        end
      end

      context "with the test environment in a sandbox" do
        let(:sandbox) { create(:organization, :sandbox, production_organization: organization) }
        let(:create_args) { super().merge(organization_id: sandbox.id) }

        it "creates the integration" do
          result = service_call

          expect(result).to be_success
          expect(result.integration.organization).to eq(sandbox)
          expect(result.integration.environment).to eq("test")
        end
      end
    end
  end
end
