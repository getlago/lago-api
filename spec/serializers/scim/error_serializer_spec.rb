# frozen_string_literal: true

require "rails_helper"

RSpec.describe Scim::ErrorSerializer do
  subject(:serializer) { described_class.new(status: 404, detail: "Resource not found") }

  it "serializes the RFC 7644 error envelope with the status as a string" do
    expect(serializer.serialize).to eq(
      schemas: ["urn:ietf:params:scim:api:messages:2.0:Error"],
      status: "404",
      detail: "Resource not found"
    )
  end

  context "with a scim_type" do
    subject(:serializer) { described_class.new(status: 400, detail: "Invalid body", scim_type: "invalidSyntax") }

    it "adds the scimType" do
      expect(serializer.serialize).to eq(
        schemas: ["urn:ietf:params:scim:api:messages:2.0:Error"],
        status: "400",
        detail: "Invalid body",
        scimType: "invalidSyntax"
      )
    end
  end
end
