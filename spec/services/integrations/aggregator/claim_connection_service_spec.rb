# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Aggregator::ClaimConnectionService do
  subject(:result) { described_class.call(integration:, backfill:, dry_run:) }

  let(:organization) { create(:organization) }
  let(:integration) { build(:xero_integration, organization:, secrets: {connection_id:}.to_json) }
  let(:connection_id) { "xero-connection-1" }
  let(:dry_run) { false }
  let(:backfill) { false }
  let(:connection_url) { "https://api.nango.dev/connections/#{connection_id}?provider_config_key=xero" }
  let(:list_url) { "https://api.nango.dev/connections?connectionId=#{connection_id}" }
  let(:tags) { {} }
  let(:log_output) { StringIO.new }
  let!(:patch_stub) { stub_nango_connection(connection_id:, provider_config_key: "xero", tags:) }

  before do
    allow(Rails).to receive(:logger).and_return(ActiveSupport::Logger.new(log_output))
  end

  shared_examples "a refused claim" do |reason|
    it "refuses the connection without writing its tags" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ForbiddenFailure)
      expect(result.error.code).to eq("connection_not_owned")
      expect(patch_stub).not_to have_been_requested
      expect(log_output.string).to include("Nango connection claim refused", reason)
      expect(log_output.string).not_to include(connection_id)
    end
  end

  context "when the connection has no organization tag" do
    let(:tags) { {"end_user_id" => "someone"} }

    it_behaves_like "a refused claim", "not_tagged"
  end

  context "when the connection has no organization tag, with backfill" do
    let(:backfill) { true }
    let(:tags) { {"end_user_id" => "someone"} }

    it "tags it with the organization, keeping the other tags" do
      expect(result).to be_success
      expect(result.claimed).to eq(true)
      expect(
        a_request(:patch, connection_url).with(
          body: {tags: {"end_user_id" => "someone", "organization_id" => organization.id}}.to_json,
          headers: {"Authorization" => "Bearer #{ENV["NANGO_SECRET_KEY"]}"}
        )
      ).to have_been_made.once
    end

    context "with dry_run" do
      let(:dry_run) { true }

      it "reports the claim without writing the tag" do
        expect(result).to be_success
        expect(result.claimed).to eq(true)
        expect(patch_stub).not_to have_been_requested
      end
    end
  end

  context "when the connection is tagged with the organization" do
    let(:tags) { {"organization_id" => organization.id} }

    it "accepts it without writing" do
      expect(result).to be_success
      expect(result.claimed).to eq(false)
      expect(patch_stub).not_to have_been_requested
    end
  end

  context "when the connection is tagged with another organization" do
    let(:tags) { {"organization_id" => create(:organization).id} }

    it_behaves_like "a refused claim", "tagged_with_another_organization"
  end

  context "when another organization already has an integration with the connection id" do
    let(:tags) { {"organization_id" => organization.id} }

    before { create(:netsuite_integration, secrets: {connection_id:, client_secret: "secret"}.to_json) }

    it_behaves_like "a refused claim", "used_by_another_organization"

    it "does not ask Nango" do
      result

      expect(a_request(:get, list_url)).not_to have_been_made
    end

    context "with backfill" do
      let(:backfill) { true }

      it "only relies on the Nango tag" do
        expect(result).to be_success
      end
    end
  end

  context "when another organization has an integration with a different connection id" do
    let(:tags) { {"organization_id" => organization.id} }

    before { create(:xero_integration, secrets: {connection_id: "xero-connection-2"}.to_json) }

    it "accepts it" do
      expect(result).to be_success
      expect(patch_stub).not_to have_been_requested
    end
  end

  context "when an integration of the same organization uses the connection id" do
    let(:tags) { {"organization_id" => organization.id} }

    before { create(:xero_integration, organization:, secrets: {connection_id:}.to_json) }

    it "accepts it" do
      expect(result).to be_success
    end
  end

  context "when Nango does not know the connection" do
    # The list answers 200 with an empty set for an unknown id, it never returns 404.
    before do
      stub_request(:get, list_url).to_return(
        status: 200, body: {connections: []}.to_json, headers: {"Content-Type" => "application/json"}
      )
    end

    it "returns a connection_not_found failure without writing a tag" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ThirdPartyFailure)
      expect(result.error.error_code).to eq("connection_not_found")
      expect(patch_stub).not_to have_been_requested
    end
  end

  context "when the id exists only under another provider config key" do
    # Nango keys a connection by id and provider config key: a result under another key is another integration's.
    before do
      stub_request(:get, list_url).to_return(
        status: 200,
        body: {connections: [
          {connection_id:, provider_config_key: "quickbooks", tags: {"organization_id" => create(:organization).id}}
        ]}.to_json,
        headers: {"Content-Type" => "application/json"}
      )
    end

    it "does not read the other integration's tags and reports it not found" do
      expect(result).not_to be_success
      expect(result.error.error_code).to eq("connection_not_found")
      expect(patch_stub).not_to have_been_requested
    end
  end

  context "when the id is shared across providers" do
    before do
      stub_request(:get, list_url).to_return(
        status: 200,
        body: {connections: [
          {connection_id:, provider_config_key: "quickbooks", tags: {"organization_id" => create(:organization).id}},
          {connection_id:, provider_config_key: "xero", tags: {"organization_id" => organization.id}}
        ]}.to_json,
        headers: {"Content-Type" => "application/json"}
      )
    end

    it "reads only this provider's connection" do
      expect(result).to be_success
      expect(result.claimed).to eq(false)
      expect(patch_stub).not_to have_been_requested
    end
  end

  context "when the claim read answers 404" do
    before { stub_request(:get, list_url).to_return(status: 404, body: {error: "not found"}.to_json) }

    it "returns a connection_not_found failure" do
      expect(result).not_to be_success
      expect(result.error.error_code).to eq("connection_not_found")
    end
  end

  context "when Nango fails" do
    before { stub_request(:get, list_url).to_return(status: 500, body: "fake-access-token") }

    it "returns a lookup failure without the Nango body" do
      expect(result).not_to be_success
      expect(result.error.error_code).to eq("connection_lookup_failed")
      expect(result.error.message).not_to include("fake-access-token")
      expect(log_output.string).not_to include("fake-access-token")
      expect(log_output.string).not_to include(connection_id)
    end
  end

  context "when the connection cannot be reached" do
    before { stub_request(:get, list_url).to_raise(Errno::ECONNREFUSED) }

    it "returns a lookup failure" do
      expect(result.error.error_code).to eq("connection_lookup_failed")
    end
  end

  context "when the tag cannot be written" do
    let(:backfill) { true }

    before { stub_request(:patch, connection_url).to_return(status: 500, body: "") }

    it "returns a lookup failure" do
      expect(result).not_to be_success
      expect(result.error.error_code).to eq("connection_lookup_failed")
    end
  end

  [Net::WriteTimeout, Errno::EPIPE, IOError, Net::HTTPBadResponse].each do |error_class|
    context "when writing the tag breaks with #{error_class}" do
      let(:backfill) { true }

      before { stub_request(:patch, connection_url).to_raise(error_class) }

      it "returns a lookup failure" do
        expect(result.error.error_code).to eq("connection_lookup_failed")
      end
    end
  end

  context "with a sandbox QuickBooks integration flagged with a realm id mismatch" do
    let(:integration) do
      build(:quickbooks_integration, organization:, secrets: {connection_id:}.to_json,
        settings: {sandbox: true, realm_id: "1", realm_id_mismatch: true})
    end

    before { stub_nango_connection(connection_id:, provider_config_key: "quickbooks-sandbox", tags: {"organization_id" => organization.id}) }

    it "reads the connection of the sandbox provider config key from the list" do
      expect(result).to be_success
      expect(a_request(:get, "https://api.nango.dev/connections").with(query: {connectionId: connection_id}))
        .to have_been_made.once
    end
  end

  describe "with tag_if_unowned (reconnect)" do
    subject(:result) { described_class.call(integration:, tag_if_unowned: true) }

    context "when the connection has no organization tag and no other organization uses its id" do
      let(:tags) { {"end_user_id" => "someone"} }

      it "claims it, keeping the other tags" do
        expect(result).to be_success
        expect(result.claimed).to eq(true)
        expect(
          a_request(:patch, connection_url).with(
            body: {tags: {"end_user_id" => "someone", "organization_id" => organization.id}}.to_json
          )
        ).to have_been_made.once
      end
    end

    context "when another organization already uses the connection id" do
      before { create(:netsuite_integration, secrets: {connection_id:, client_secret: "secret"}.to_json) }

      it "refuses it and writes no tag, unlike backfill" do
        expect(result).not_to be_success
        expect(result.error.code).to eq("connection_not_owned")
        expect(patch_stub).not_to have_been_requested
        expect(a_request(:get, list_url)).not_to have_been_made
      end
    end

    context "when the connection is already tagged with another organization" do
      let(:tags) { {"organization_id" => create(:organization).id} }

      it "refuses it and writes no tag" do
        expect(result).not_to be_success
        expect(result.error.code).to eq("connection_not_owned")
        expect(patch_stub).not_to have_been_requested
      end
    end
  end
end
