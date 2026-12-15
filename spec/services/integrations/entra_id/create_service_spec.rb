# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::EntraId::CreateService do
  include_context "with mocked security logger"

  let(:service) { described_class.new(membership.user) }
  let(:organization) { create_default(:organization) }
  let(:membership) { create(:membership) }
  let(:domain) { "foo.bar" }
  let(:tenant_id) { SecureRandom.uuid }
  let(:host) { "login.microsoftonline.us" }

  describe "#call" do
    subject(:service_call) { service.call(**create_args) }

    let(:create_args) do
      {
        organization_id: organization.id,
        client_id: "cl1",
        client_secret: "secret",
        domain:,
        tenant_id:,
        host:
      }
    end

    context "without premium license" do
      it "does not create an integration" do
        expect { service_call }.not_to change(Integrations::EntraIdIntegration, :count)
      end

      it "returns an error" do
        result = service_call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("premium_integration_missing")
      end
    end

    context "with premium license", :premium do
      context "with entra_id premium integration not present" do
        it "returns an error" do
          result = service_call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ForbiddenFailure)
          expect(result.error.code).to eq("premium_integration_missing")
        end
      end

      context "when entra_id is turned off after the organization was loaded" do
        before do
          organization.update!(premium_integrations: ["entra_id"])
          stale = Organization.find(organization.id)
          Organization.find(organization.id).update!(premium_integrations: [])
          allow(Organization).to receive(:find_by).and_call_original
          allow(Organization).to receive(:find_by).with(id: organization.id).and_return(stale)
        end

        it "reads the premium integrations under the lock and creates nothing" do
          expect(service_call.error.code).to eq("premium_integration_missing")
          expect(Integrations::EntraIdIntegration.count).to eq(0)
        end
      end

      context "with entra_id premium integration present" do
        before { organization.update!(premium_integrations: ["entra_id"]) }

        context "without validation errors" do
          it "creates an integration" do
            expect { service_call }.to change(Integrations::EntraIdIntegration, :count).by(1)

            integration = Integrations::EntraIdIntegration.order(:created_at).last
            expect(integration.domain).to eq(domain)
            expect(integration.tenant_id).to eq(tenant_id)
          end

          it "has no additional domain" do
            expect(service_call.integration.additional_domains).to eq([])
          end

          context "with additional domains" do
            let(:create_args) { super().merge(additional_domains: ["DE.foo.bar", "us.foo.bar"]) }

            it "stores them normalized" do
              expect(service_call.integration.reload.additional_domains).to eq(["de.foo.bar", "us.foo.bar"])
            end
          end

          it "enables entra_id authentication" do
            service_call
            expect(organization.reload).to be_entra_id_authentication_enabled
          end

          context "when the organization has a sandbox" do
            let(:sandbox) { create(:organization, :sandbox, production_organization: organization) }

            before { sandbox }

            it "adds Entra ID to the sandbox's login methods, without an integration of its own" do
              expect(service_call).to be_success
              expect(sandbox.reload.authentication_methods).to eq(%w[email_password google_oauth entra_id])
              expect(sandbox.integrations).to be_empty
            end
          end

          it_behaves_like "produces a security log", "integration.created" do
            before { service_call }
          end
        end

        context "with an invalid additional domain" do
          let(:create_args) { super().merge(additional_domains: ["com"]) }

          it "returns an error" do
            result = service_call

            expect(result).not_to be_success
            expect(result.error.messages[:additional_domains]).to eq(["invalid_format"])
          end
        end

        context "with validation error" do
          let(:domain) { nil }

          it "returns an error" do
            result = service_call

            expect(result).not_to be_success
            expect(result.error).to be_a(BaseService::ValidationFailure)
            expect(result.error.messages[:domain]).to eq(["value_is_mandatory"])
          end
        end
      end
    end
  end
end
