# frozen_string_literal: true

module Scim
  # The RFC 7644 list envelope, for resources already serialized. CollectionSerializer renders `data` and `meta`.
  class ListResponseSerializer
    SCHEMA = "urn:ietf:params:scim:api:messages:2.0:ListResponse"

    def initialize(resources:, total_results: resources.size, start_index: 1)
      @resources = resources
      @total_results = total_results
      @start_index = start_index
    end

    def serialize
      {
        schemas: [SCHEMA],
        totalResults: total_results,
        startIndex: start_index,
        itemsPerPage: resources.size,
        Resources: resources
      }
    end

    private

    attr_reader :resources, :total_results, :start_index
  end
end
