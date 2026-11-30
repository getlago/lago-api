# frozen_string_literal: true

module Types
  module Products
    class UpdateInput < BaseInputObject
      graphql_name "UpdateInput"

      description "Update product input arguments"

      argument :id, ID, required: true

      argument :code, String, required: false
      argument :description, String, required: false
      argument :invoice_display_name, String, required: false
      argument :name, String, required: false
      argument :product_category_id, ID, required: false
    end
  end
end
