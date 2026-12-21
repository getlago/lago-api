# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Xero::CreateService do
  include_context "with mocked security logger"

  before { stub_nango_connections(tags: {"organization_id" => organization.id}) }

  let(:service) { described_class.new(membership.user) }
  let(:organization) { create_default(:organization) }
  let(:membership) { create(:membership) }

  describe "#call" do
    subject(:service_call) { service.call(**create_args) }

    let(:name) { "Xero 1" }

    let(:create_args) do
      {
        name:,
        code: "xero1",
        organization_id: organization.id,
        connection_id: "conn1"
      }
    end

    context "without premium license" do
      it "does not create an integration" do
        expect { service_call }.not_to change(Integrations::XeroIntegration, :count)
      end

      it "returns an error" do
        result = service_call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("premium_integration_missing")
      end
    end

    context "with premium license", :premium do
      context "when xero premium integration is not present" do
        it "returns an error" do
          result = service_call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ForbiddenFailure)
          expect(result.error.code).to eq("premium_integration_missing")
        end
      end

      context "when xero premium integration is present" do
        before do
          organization.update!(premium_integrations: ["xero"])
        end

        context "without validation errors" do
          it "reads the Nango connection without writing its tags" do
            service_call

            expect(a_request(:get, %r{api\.nango\.dev/connections\?})).to have_been_made.at_least_once
            expect(a_request(:patch, %r{api\.nango\.dev/connections/})).not_to have_been_made
          end

          it "creates an integration" do
            expect { service_call }.to change(Integrations::XeroIntegration, :count).by(1)

            integration = Integrations::XeroIntegration.order(:created_at).last
            expect(integration.name).to eq(name)
          end

          it "returns an integration in result object" do
            result = service_call

            expect(result.integration).to be_a(Integrations::XeroIntegration)
          end

          it "calls Integrations::Aggregator::PerformSyncJob" do
            expect { service_call }.to have_enqueued_job(Integrations::Aggregator::PerformSyncJob)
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
        organization.update!(premium_integrations: ["xero"])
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
        organization.update!(premium_integrations: ["xero"])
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
