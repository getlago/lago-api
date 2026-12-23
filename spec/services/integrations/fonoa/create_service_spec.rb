# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Fonoa::CreateService do
  include_context "with mocked security logger"

  let(:service) { described_class.new(membership.user) }

  let_it_be(:membership) { create(:membership) }
  let_it_be(:organization) { create_default(:organization, premium_integrations: ["fonoa"]) }

  describe "TAX_CODES" do
    it "holds unique Fonoa codes with a label" do
      codes = described_class::TAX_CODES.map(&:first)

      expect(codes).not_to be_empty
      expect(codes).to all(match(/\Af[gs]_\d{10}\z/))
      expect(codes.uniq.size).to eq(codes.size)
      expect(described_class::TAX_CODES.map(&:last)).to all(be_present)
    end
  end

  describe "#call" do
    subject(:service_call) { service.call(**create_args) }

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

    shared_examples "a failure that saves nothing" do |error_class|
      it "returns the error and saves nothing" do
        result = service_call

        expect(result).not_to be_success
        expect(result.error).to be_a(error_class)
        expect(Integrations::FonoaIntegration.count).to eq(0)
        expect(IntegrationItem.count).to eq(0)
      end
    end

    context "without premium license" do
      it_behaves_like "a failure that saves nothing", BaseService::ForbiddenFailure
    end

    context "when the organization does not have the Fonoa premium integration", :premium do
      let(:create_args) { super().merge(organization_id: create(:organization, premium_integrations: []).id) }

      it_behaves_like "a failure that saves nothing", BaseService::ForbiddenFailure

      it "returns the premium integration missing code" do
        expect(service_call.error.code).to eq("premium_integration_missing")
      end
    end

    context "with premium license", :premium do
      context "with valid arguments" do
        it "creates the integration" do
          expect { service_call }.to change(Integrations::FonoaIntegration, :count).by(1)

          integration = Integrations::FonoaIntegration.order(:created_at).last
          expect(integration.name).to eq("Fonoa 1")
          expect(integration.code).to eq("fonoa1")
          expect(integration.api_key).to eq("123456789")
          expect(integration.environment).to eq("test")
          expect(integration.lookup_enabled).to be(true)
        end

        it "stores one tax item per code of the file" do
          result = service_call

          items = result.integration.integration_items.where(item_type: :tax)
          expect(items.pluck(:external_id, :external_name)).to match_array(described_class::TAX_CODES)
          expect(items.find_by(external_id: "fs_0504020000").external_name).to eq("Software as a Service (SaaS) - Business use")
          expect(items.pluck(:organization_id).uniq).to eq([organization.id])
        end

        it "returns an integration in result object" do
          expect(service_call.integration).to be_a(Integrations::FonoaIntegration)
        end

        it_behaves_like "produces a security log", "integration.created" do
          before { service_call }
        end
      end

      context "with a validation error" do
        let(:environment) { "unknown" }

        it_behaves_like "a failure that saves nothing", BaseService::ValidationFailure

        it "returns the validation errors" do
          expect(service_call.error.messages).to eq(environment: ["value_is_invalid"])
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

          it "refuses the environment" do
            expect(service_call.error.messages).to eq(environment: ["sandbox_requires_test_credentials"])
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
