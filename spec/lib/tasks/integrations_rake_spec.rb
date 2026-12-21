# frozen_string_literal: true

require "rails_helper"
require "rake"

describe "integrations:tag_nango_connections" do # rubocop:disable RSpec/DescribeClass
  subject(:tag_connections) { task.invoke }

  let(:task) { Rake::Task["integrations:tag_nango_connections"] }
  let(:organization) { create(:organization) }
  let(:dry_run) { "false" }

  let!(:untagged) { create(:xero_integration, organization:, secrets: {connection_id: "xero-untagged"}.to_json) }
  let!(:shared) do
    create_list(:hubspot_integration, 2, secrets: {connection_id: "hubspot-shared"}.to_json)
  end
  let!(:untagged_patch) { stub_nango_connection(connection_id: "xero-untagged", provider_config_key: "xero") }
  let!(:shared_patch) { stub_nango_connection(connection_id: "hubspot-shared", provider_config_key: "hubspot") }

  before do
    Rake.application.rake_require("tasks/integrations")
    Rake::Task.define_task(:environment)
    task.reenable
    stub_const("ENV", ENV.to_h.merge("DRY_RUN" => dry_run))
  end

  it "tags the unclaimed connections and reports the shared ones without touching them" do
    expect { tag_connections }.to output(
      satisfy do |out|
        out.include?("1 shared connection ids") &&
          out.include?("SHARED across organizations") &&
          shared.all? { |integration| out.include?(integration.id) } &&
          out.include?("TAGGED #{untagged.type}:#{untagged.id} (org #{organization.id})") &&
          out.include?("tagged: 1") &&
          %w[xero-untagged hubspot-shared].none? { |connection_id| out.include?(connection_id) }
      end
    ).to_stdout

    expect(untagged_patch).to have_been_requested.once
    expect(shared_patch).not_to have_been_requested
    expect(a_request(:get, "https://api.nango.dev/connections").with(query: {connectionId: "hubspot-shared"}))
      .not_to have_been_made
  end

  context "with a connection tagged with another organization" do
    before do
      stub_nango_connection(
        connection_id: "xero-untagged",
        provider_config_key: "xero",
        tags: {"organization_id" => create(:organization).id}
      )
    end

    it "reports it as failed" do
      expect { tag_connections }.to output(a_string_including("FAILED", untagged.id)).to_stdout
    end
  end

  context "with a connection already tagged with its organization" do
    before do
      stub_nango_connection(
        connection_id: "xero-untagged",
        provider_config_key: "xero",
        tags: {"organization_id" => organization.id}
      )
    end

    it "lists it as already owned" do
      expect { tag_connections }.to output(a_string_including("ALREADY OWNED #{untagged.type}:#{untagged.id}")).to_stdout
    end
  end

  context "when Nango no longer has the connection" do
    let(:dry_run) { "true" }

    before do
      stub_request(:get, "https://api.nango.dev/connections")
        .with(query: {connectionId: "xero-untagged"})
        .to_return(status: 200, body: {connections: []}.to_json, headers: {"Content-Type" => "application/json"})
    end

    it "reports it as failed instead of counting it as a tag" do
      expect { tag_connections }.to output(
        satisfy { |out| out.include?("FAILED #{untagged.type}:#{untagged.id}") && !out.include?("WOULD TAG #{untagged.type}:#{untagged.id}") }
      ).to_stdout
      expect(untagged_patch).not_to have_been_requested
    end
  end

  context "with DRY_RUN" do
    let(:dry_run) { "true" }

    it "writes no tag" do
      expect { tag_connections }.to output(
        a_string_including("DRY RUN", "WOULD TAG #{untagged.type}:#{untagged.id}")
      ).to_stdout
      expect(untagged_patch).not_to have_been_requested
    end
  end
end
