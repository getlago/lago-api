# frozen_string_literal: true

module Scim
  # The RFC 7644 error envelope. Lago's ErrorSerializer renders `{message}` and cannot carry the SCIM schema.
  class ErrorSerializer
    SCHEMA = "urn:ietf:params:scim:api:messages:2.0:Error"

    def initialize(status:, detail:, scim_type: nil)
      @status = status
      @detail = detail
      @scim_type = scim_type
    end

    def serialize
      {
        schemas: [SCHEMA],
        status: status.to_s,
        detail:,
        scimType: scim_type
      }.compact
    end

    private

    attr_reader :status, :detail, :scim_type
  end
end
