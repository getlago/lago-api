# frozen_string_literal: true

module Scim
  # What the SCIM API supports, for identity providers (RFC 7644 section 4).
  class DiscoveryController < BaseController
    # Add an entry only with its endpoint: identity providers call what is listed. It is a hash with a string `id` and
    # the attributes of RFC 7643 section 6 or 7, without `schemas` and `meta`, which are added when it is rendered.
    RESOURCE_TYPES = [].freeze
    SCHEMAS = [].freeze

    before_action :refuse_filter

    def service_provider_config
      render_scim(Scim::ServiceProviderConfigSerializer.new.serialize)
    end

    def resource_types
      render_list(serialized_resource_types)
    end

    def resource_type
      render_entry(serialized_resource_types)
    end

    def schemas
      render_list(serialized_schemas)
    end

    def schema
      render_entry(serialized_schemas)
    end

    private

    # RFC 7644 section 4: a filter is refused, so that a client does not take the full list for a filtered one.
    def refuse_filter
      if request.query_parameters.key?("filter")
        render_scim_error(status: 403, detail: "Filtering is not supported on this endpoint")
      end
    end

    def serialized_resource_types
      RESOURCE_TYPES.map { serialize_entry(it, type: "ResourceType", collection: "ResourceTypes") }
    end

    def serialized_schemas
      SCHEMAS.map { serialize_entry(it, type: "Schema", collection: "Schemas") }
    end

    def serialize_entry(entry, type:, collection:)
      {
        schemas: ["urn:ietf:params:scim:schemas:core:2.0:#{type}"],
        **entry,
        meta: Scim::MetaSerializer.new(resource_type: type, path: "#{collection}/#{entry[:id]}").serialize
      }
    end

    def render_list(resources)
      render_scim(Scim::ListResponseSerializer.new(resources:).serialize)
    end

    def render_entry(entries)
      entry = entries.find { it[:id] == params[:id] }
      if entry
        render_scim(entry)
      else
        not_found
      end
    end
  end
end
