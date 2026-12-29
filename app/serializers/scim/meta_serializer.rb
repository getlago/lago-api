# frozen_string_literal: true

module Scim
  # The RFC 7643 `meta` attribute. Static resources, such as the discovery ones, have no record and no dates.
  class MetaSerializer
    def initialize(resource_type:, path:, record: nil)
      @resource_type = resource_type
      @path = path
      @record = record
    end

    def serialize
      {
        resourceType: resource_type,
        location: File.join(ENV["LAGO_API_URL"], "scim/v2", path),
        **dates
      }
    end

    private

    attr_reader :resource_type, :path, :record

    def dates
      if record
        {created: record.created_at.utc.iso8601, lastModified: record.updated_at.utc.iso8601}
      else
        {}
      end
    end
  end
end
