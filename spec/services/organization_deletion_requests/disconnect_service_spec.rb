# frozen_string_literal: true

require "rails_helper"

RSpec.describe OrganizationDeletionRequests::DisconnectService do
  subject(:result) { described_class.call(organizations: [sandbox, organization]) }

  let(:organization) { create(:organization, :with_sandbox) }
  let(:sandbox) { organization.sandbox_organization }
  let(:stripe_provider) { create(:stripe_provider, organization:, webhook_id: "we_live") }
  let(:deleted_stripe_provider) { create(:stripe_provider, organization: sandbox, webhook_id: "we_test") }
  let(:other_stripe_provider) { create(:stripe_provider, webhook_id: "we_other") }
  let(:connection_id) { "shared-connection" }
  let(:netsuite) { create(:netsuite_integration, organization:, secrets: {connection_id:, client_secret: "secret"}.to_json) }
  let(:sandbox_netsuite) { create(:netsuite_integration, organization: sandbox, secrets: {connection_id:, client_secret: "secret"}.to_json) }
  let(:xero) { create(:xero_integration, organization: sandbox) }
  let(:netsuite_url) { "https://api.nango.dev/connection/#{connection_id}?provider_config_key=netsuite-tba" }
  let(:xero_url) { "https://api.nango.dev/connection/#{xero.connection_id}?provider_config_key=xero" }

  before do
    [stripe_provider, other_stripe_provider, netsuite, sandbox_netsuite, xero]
    deleted_stripe_provider.discard!
    create(:salesforce_integration, organization:)

    stub_request(:delete, %r{api\.stripe\.com/v1/webhook_endpoints/})
      .to_return(status: 200, body: {object: "webhook_endpoint", deleted: true}.to_json)
    stub_request(:delete, netsuite_url).to_return(status: 204)
    stub_request(:delete, xero_url).to_return(status: 204)
  end

  it "unregisters the Stripe endpoints of both organizations, deleted connections included" do
    expect(result).to be_success
    expect(a_request(:delete, "https://api.stripe.com/v1/webhook_endpoints/we_live")).to have_been_made.once
    expect(a_request(:delete, "https://api.stripe.com/v1/webhook_endpoints/we_test")).to have_been_made.once
    expect(a_request(:delete, "https://api.stripe.com/v1/webhook_endpoints/we_other")).not_to have_been_made
  end

  it "deletes the Nango connections, even one the two organizations share" do
    expect(result).to be_success
    expect(a_request(:delete, netsuite_url)).to have_been_made.twice
    expect(a_request(:delete, xero_url)).to have_been_made.once
    expect(a_request(:delete, /api\.nango\.dev/)).to have_been_made.times(3)
  end

  context "when another organization shares a Nango connection" do
    before { create(:netsuite_integration, secrets: {connection_id:, client_secret: "secret"}.to_json) }

    it "keeps it" do
      expect(result).to be_success
      expect(a_request(:delete, netsuite_url)).not_to have_been_made
    end
  end

  context "when Nango fails" do
    before { stub_request(:delete, xero_url).to_return(status: 503) }

    it "raises" do
      expect { result }.to raise_error(Integrations::Aggregator::DeleteConnectionService::DeletionFailed)
    end
  end
end
