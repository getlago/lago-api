# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Fonoa::CreateService do
  include_context "with mocked security logger"

  let(:service) { described_class.new(membership.user) }

  let_it_be(:membership) { create(:membership) }
  let_it_be(:organization) { create_default(:organization, premium_integrations: ["fonoa"]) }

  describe "#call" do
    subject(:service_call) { service.call(**create_args) }

    let(:url) { "https://codes.example.com/fonoa.csv" }
    let(:env_url) { url }
    let(:body) { "code,label\nFR-1, Standard \nFR-2,Reduced\n" }
    let(:environment) { "test" }
    let(:calculations_url) { %r{\Ahttps://api(-demo)?\.fonoa\.com/tax/v2/calculations\z} }
    let(:check_status) { 200 }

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
      stub_request(:post, calculations_url)
        .to_return(status: check_status, body: {data: {id: "calc_1", result: {items: []}}}.to_json)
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

    context "when the organization does not have the Fonoa premium integration", :premium do
      let(:create_args) { super().merge(organization_id: create(:organization, premium_integrations: []).id) }

      it_behaves_like "a failure that saves nothing", BaseService::ForbiddenFailure

      it "returns the premium integration missing code without calling Fonoa" do
        expect(service_call.error.code).to eq("premium_integration_missing")
        expect(a_request(:post, calculations_url)).not_to have_been_made
      end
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

        it "checks the API key with Fonoa before saving" do
          service_call

          expect(
            a_request(:post, "https://api-demo.fonoa.com/tax/v2/calculations")
              .with(headers: {"Ocp-Apim-Subscription-Key" => "123456789"})
          ).to have_been_made.once
        end

        context "when the URL has a query string" do
          let(:env_url) { "https://codes.example.com/pub?gid=0&output=csv" }
          let(:url) { env_url }

          it "sends the query to the file host" do
            expect(service_call).to be_success
            expect(a_request(:get, "https://codes.example.com/pub?gid=0&output=csv")).to have_been_made.once
          end
        end

        it_behaves_like "produces a security log", "integration.created" do
          before { service_call }
        end

        context "with a byte order mark" do
          let(:body) { "\uFEFFcode,label\nFR-1,Standard\n" }

          it "reads the file" do
            result = service_call

            expect(result).to be_success
            expect(IntegrationItem.pluck(:external_id, :external_name)).to eq([%w[FR-1 Standard]])
          end
        end

        context "with blank rows" do
          let(:body) { "code,label\nFR-1,Standard\n\n,\n , \nFR-2,Reduced\n\n" }

          it "ignores them" do
            result = service_call

            expect(result).to be_success
            expect(IntegrationItem.pluck(:external_id, :external_name)).to match_array([%w[FR-1 Standard], %w[FR-2 Reduced]])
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

      context "when the network is unreachable" do
        before { stub_request(:get, url).to_raise(Errno::ENETUNREACH) }

        it_behaves_like "a download failure"
      end

      context "when the request write times out" do
        before { stub_request(:get, url).to_raise(Net::WriteTimeout) }

        it_behaves_like "a download failure"
      end

      context "when the URL is malformed" do
        let(:env_url) { "https://codes.example.com:port/fonoa.csv" }

        it_behaves_like "a download failure"

        it "names the error class only" do
          expect(service_call.error.error_message).to eq("URI::InvalidURIError")
        end
      end

      context "when the URL has no path" do
        let(:env_url) { "https://codes.example.com" }

        it_behaves_like "a download failure"
      end

      context "when the URL is not HTTP" do
        let(:env_url) { "ftp://codes.example.com/fonoa.csv" }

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

      context "when the file is not valid UTF-8" do
        let(:body) { "code,label\nFR-1,R\xE9duit\n".b }

        it_behaves_like "an invalid file"
      end

      context "when Fonoa refuses the API key" do
        let(:check_status) { 401 }

        it_behaves_like "a failure that saves nothing", BaseService::ValidationFailure

        it "answers invalid_api_key without downloading the file" do
          expect(service_call.error.messages).to eq(api_key: ["invalid_api_key"])
          expect(a_request(:get, url)).not_to have_been_made
        end
      end

      context "when Fonoa is unavailable during the check" do
        let(:check_status) { 503 }

        before { stub_const("LagoHttpClient::Client::RETRY_BACKOFF_RANGE", 0.0..0.0) }

        it_behaves_like "a failure that saves nothing", BaseService::ThirdPartyFailure

        it "returns the Fonoa failure" do
          expect(service_call.error.error_code).to eq("service_unavailable")
          expect(a_request(:get, url)).not_to have_been_made
        end
      end

      context "with a validation error" do
        let(:environment) { "unknown" }

        it_behaves_like "a failure that saves nothing", BaseService::ValidationFailure

        it "does not call Fonoa or download the file" do
          service_call

          expect(a_request(:post, calculations_url)).not_to have_been_made
          expect(a_request(:get, url)).not_to have_been_made
        end

        context "when the file host is down" do
          before { stub_request(:get, url).to_timeout }

          it "returns the validation errors" do
            expect(service_call.error.messages).to eq(environment: ["value_is_invalid"])
          end
        end
      end

      context "when a concurrent request creates the same code" do
        before do
          create(:fonoa_integration, organization:, code: "fonoa1")
          # The uniqueness validation ran before the concurrent request committed.
          allow_any_instance_of(ActiveRecord::Validations::UniquenessValidator).to receive(:validate_each) # rubocop:disable RSpec/AnyInstance
        end

        it "returns the validation error of a taken value and saves no tax code" do
          result = service_call

          expect(result.error.messages).to eq(code: ["value_already_exist"])
          expect(IntegrationItem.count).to eq(0)
        end
      end

      context "with the production environment" do
        let(:environment) { "production" }

        it "creates the integration in a production organization" do
          result = service_call

          expect(result).to be_success
          expect(result.integration.environment).to eq("production")
        end

        context "when the organization is a sandbox" do
          let(:sandbox) { create(:organization, :sandbox, production_organization: organization, premium_integrations: ["fonoa"]) }
          let(:create_args) { super().merge(organization_id: sandbox.id) }

          it_behaves_like "a failure that saves nothing", BaseService::ValidationFailure

          it "refuses the environment without calling Fonoa or downloading the file" do
            expect(service_call.error.messages).to eq(environment: ["sandbox_requires_test_credentials"])
            expect(a_request(:post, calculations_url)).not_to have_been_made
            expect(a_request(:get, url)).not_to have_been_made
          end

          context "when the organization becomes a sandbox during the download" do
            let(:create_args) { super().merge(organization_id: organization.id) }

            before do
              # The early check reads a production organization, the check under the lock a sandbox.
              allow_any_instance_of(Organization).to receive(:sandbox?).and_return(false, true) # rubocop:disable RSpec/AnyInstance
            end

            it_behaves_like "a failure that saves nothing", BaseService::ValidationFailure

            it "refuses the environment under the lock" do
              expect(service_call.error.messages).to eq(environment: ["sandbox_requires_test_credentials"])
            end
          end
        end
      end

      context "with the test environment in a sandbox" do
        let(:sandbox) { create(:organization, :sandbox, production_organization: organization, premium_integrations: ["fonoa"]) }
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
