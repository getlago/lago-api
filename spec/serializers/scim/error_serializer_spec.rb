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
end
