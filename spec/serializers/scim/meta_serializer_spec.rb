# frozen_string_literal: true

require "rails_helper"

RSpec.describe Scim::MetaSerializer do
  subject(:serializer) { described_class.new(resource_type: "Group", path: "Groups/123", record:) }

  let(:record) do
    build(
      :scim_group,
      created_at: Time.utc(2026, 1, 31, 20, 30, 15),
      updated_at: Time.utc(2026, 2, 1, 3, 0, 0)
    )
  end
  let(:api_url) { "https://api.example.com" }

  before { ENV["LAGO_API_URL"] = api_url }

  it "serializes the resource type, the absolute location and the dates" do
    expect(serializer.serialize).to eq(
      resourceType: "Group",
      location: "https://api.example.com/scim/v2/Groups/123",
      created: "2026-01-31T20:30:15Z",
      lastModified: "2026-02-01T03:00:00Z"
    )
  end

  context "when the API URL ends with a slash" do
    let(:api_url) { "https://api.example.com/" }

    it "does not double the slash in the location" do
      expect(serializer.serialize[:location]).to eq("https://api.example.com/scim/v2/Groups/123")
    end
  end

  context "when the dates of the record are in another time zone" do
    around { |example| Time.use_zone("Asia/Tokyo") { example.run } }

    it "renders them in UTC" do
      expect(record.created_at.utc_offset).to eq(9.hours.to_i)
      expect(serializer.serialize).to eq(
        resourceType: "Group",
        location: "https://api.example.com/scim/v2/Groups/123",
        created: "2026-01-31T20:30:15Z",
        lastModified: "2026-02-01T03:00:00Z"
      )
    end
  end

  context "when the resource is static" do
    subject(:serializer) { described_class.new(resource_type: "ServiceProviderConfig", path: "ServiceProviderConfig") }

    it "omits the dates" do
      expect(serializer.serialize).to eq(
        resourceType: "ServiceProviderConfig",
        location: "https://api.example.com/scim/v2/ServiceProviderConfig"
      )
    end
  end
end
