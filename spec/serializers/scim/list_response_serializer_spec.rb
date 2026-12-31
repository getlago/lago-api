# frozen_string_literal: true

require "rails_helper"

RSpec.describe Scim::ListResponseSerializer do
  subject(:serializer) { described_class.new(resources:, total_results: 12, start_index: 11) }

  let(:resources) { [{id: "group-11"}, {id: "group-12"}] }

  it "serializes the RFC 7644 list envelope" do
    expect(serializer.serialize).to eq(
      schemas: ["urn:ietf:params:scim:api:messages:2.0:ListResponse"],
      totalResults: 12,
      startIndex: 11,
      itemsPerPage: 2,
      Resources: [{id: "group-11"}, {id: "group-12"}]
    )
  end

  context "when only the resources are given" do
    subject(:serializer) { described_class.new(resources:) }

    it "describes a single page with every resource" do
      expect(serializer.serialize).to eq(
        schemas: ["urn:ietf:params:scim:api:messages:2.0:ListResponse"],
        totalResults: 2,
        startIndex: 1,
        itemsPerPage: 2,
        Resources: [{id: "group-11"}, {id: "group-12"}]
      )
    end

    context "when there are no resources" do
      let(:resources) { [] }

      it "keeps an empty Resources array" do
        expect(serializer.serialize).to eq(
          schemas: ["urn:ietf:params:scim:api:messages:2.0:ListResponse"],
          totalResults: 0,
          startIndex: 1,
          itemsPerPage: 0,
          Resources: []
        )
      end
    end
  end
end
