# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Avalara::CreateService do
  include_context "with mocked security logger"

  before { stub_nango_connections(tags: {"organization_id" => organization.id}) }

  let(:organization) { create_default(:organization) }
  let(:membership) { create(:membership) }

  describe "#call" do
    subject(:service_call) { described_class.call(params: create_args) }

    let(:name) { "Avalara 1" }

    let(:create_args) do
      {
        name:,
        code: "anrok1",
        organization_id: organization.id,
        connection_id: "conn1",
        account_id: "account-id1",
        company_code: "company-code1",
        license_key: "123456789"
      }
    end

    context "without premium license" do
      it "does not create an integration" do
        expect { service_call }.not_to change(Integrations::AvalaraIntegration, :count)
      end

      it "returns an error" do
        result = service_call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("premium_integration_missing")
      end
    end

    context "with premium license", :premium do
      context "when avalara premium integration is not present" do
        it "returns an error" do
          result = service_call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ForbiddenFailure)
          expect(result.error.code).to eq("premium_integration_missing")
        end
      end

      context "when avalara premium integration is present" do
        before do
          organization.update!(premium_integrations: ["avalara"])
        end

        context "without validation errors" do
          it "reads the Nango connection without writing its tags" do
            service_call

            expect(a_request(:get, %r{api\.nango\.dev/connections\?})).to have_been_made.at_least_once
            expect(a_request(:patch, %r{api\.nango\.dev/connections/})).not_to have_been_made
          end

          it "creates an integration" do
            expect { service_call }.to change(Integrations::AvalaraIntegration, :count).by(1)
          end

          it "returns an integration in result object" do
            result = service_call

            expect(result.integration).to be_a(Integrations::AvalaraIntegration)
            expect(result.integration.name).to eq(name)
            expect(result.integration.code).to eq("anrok1")
            expect(result.integration.organization).to eq(organization)
            expect(result.integration.connection_id).to eq("conn1")
            expect(result.integration.company_code).to eq("company-code1")
            expect(result.integration.account_id).to eq("account-id1")
            expect(result.integration.license_key).to eq("123456789")
          end

          it "enqueues the jobs to fetch company id" do
            service_call

            integration = Integrations::AvalaraIntegration.order(:created_at).last
            expect(Integrations::Avalara::FetchCompanyIdJob).to have_been_enqueued.with(integration:)
          end

          it_behaves_like "produces a security log", "integration.created" do
            before { service_call }
          end
        end

        context "with validation error" do
          let(:name) { nil }

          it "returns an error" do
            result = service_call

            expect(result).not_to be_success
            expect(result.error).to be_a(BaseService::ValidationFailure)
            expect(result.error.messages[:name]).to eq(["value_is_mandatory"])
            expect(a_request(:any, /api\.nango\.dev/)).not_to have_been_made
          end
        end
      end
    end

    context "when the Nango connection belongs to another organization", :premium do
      before do
        organization.update!(premium_integrations: ["avalara"])
        stub_nango_connections(tags: {"organization_id" => create(:organization).id})
      end

      it "refuses the connection without creating the integration" do
        result = nil

        expect { result = service_call }.not_to change(Integrations::BaseIntegration, :count)
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("connection_not_owned")
      end
    end

    context "when the Nango connection has no organization tag", :premium do
      before do
        organization.update!(premium_integrations: ["avalara"])
        stub_nango_connections(tags: {})
      end

      it "refuses the connection without creating the integration" do
        result = nil

        expect { result = service_call }.not_to change(Integrations::BaseIntegration, :count)
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("connection_not_owned")
      end
    end
  end
end
