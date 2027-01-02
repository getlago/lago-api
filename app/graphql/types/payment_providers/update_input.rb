# frozen_string_literal: true

module Types
  module PaymentProviders
    class UpdateInput < BaseInputObject
      graphql_name "UpdateInput"

      description "Update input arguments"

      argument :api_prefix, String, required: false
      argument :code, String, required: false
      argument :flow_id, String, required: false
      argument :id, ID, required: true
      argument :name, String, required: false
      argument :processing_channel_id, String, required: false
      argument :seller_profile, String, required: false
      argument :success_redirect_url, String, required: false

      argument :require_terms_of_service_consent, Boolean, required: false
      argument :supports_3ds, Boolean, required: false
    end
  end
end
