# frozen_string_literal: true

module Types
  module Charges
    class PresentationGroupKeyOptions < Types::BaseObject
      graphql_name "PresentationGroupKeyOptions"

      field :display_in_invoice, Boolean, null: true
    end
  end
end
