# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Hubspot::CreateService do
  include_context "with mocked security logger"

  before { stub_nango_connections(tags: {"organization_id" => organization.id}) }

  let(:organization) { create_default(:organization) }
  let(:membership) { create(:membership) }

  describe "#call" do
    subject(:service_call) { described_class.call(params: create_args) }

    let(:name) { "Hubspot 1" }
    let(:script_endpoint_url) { Faker::Internet.url }

    let(:create_args) do
      {
        name:,
        code: "hubspot1",
        organization_id: organization.id,
        connection_id: "conn1",
        client_secret: "secret",
        default_targeted_object: "test",
        sync_invoices: false,
        sync_subscriptions: false
      }
    end

    context "without premium license" do
      it "does not create an integration" do
        expect { service_call }.not_to change(Integrations::HubspotIntegration, :count)
      end

      it "returns an error" do
        result = service_call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("premium_integration_missing")
      end
    end

    context "with premium license", :premium do
      context "with hubspot premium integration not present" do
        it "returns an error" do
          result = service_call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ForbiddenFailure)
          expect(result.error.code).to eq("premium_integration_missing")
        end
      end

      context "with hubspot premium integration present" do
        before do
          organization.update!(premium_integrations: ["hubspot"])
        end

        context "without validation errors" do
          it "reads the Nango connection without writing its tags" do
            service_call

            expect(a_request(:get, %r{api\.nango\.dev/connections\?})).to have_been_made.at_least_once
            expect(a_request(:patch, %r{api\.nango\.dev/connections/})).not_to have_been_made
          end

          it "creates an integration" do
            expect { service_call }.to change(Integrations::HubspotIntegration, :count).by(1)

            integration = Integrations::HubspotIntegration.order(:created_at).last
            expect(integration.name).to eq(name)
            expect(integration.code).to eq(create_args[:code])
            expect(integration.connection_id).to eq(create_args[:connection_id])
            expect(integration.default_targeted_object).to eq(create_args[:default_targeted_object])
            expect(integration.sync_invoices).to eq(create_args[:sync_invoices])
            expect(integration.sync_subscriptions).to eq(create_args[:sync_subscriptions])
            expect(integration.organization_id).to eq(organization.id)
          end

          it "returns an integration in result object" do
            result = service_call

            expect(result.integration).to be_a(Integrations::HubspotIntegration)
          end

          it "enqueues the jobs to send token and sync objects to Hubspot" do
            service_call

            integration = Integrations::HubspotIntegration.order(:created_at).last
            expect(Integrations::Aggregator::SyncCustomObjectsAndPropertiesJob).to have_been_enqueued.with(integration:)
            expect(Integrations::Hubspot::SavePortalIdJob).to have_been_enqueued.with(integration:)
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
        organization.update!(premium_integrations: ["hubspot"])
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
        organization.update!(premium_integrations: ["hubspot"])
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
