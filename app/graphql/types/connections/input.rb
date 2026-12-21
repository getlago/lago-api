# frozen_string_literal: true

module Types
  module Connections
    class Input < Types::BaseInputObject
      graphql_name "ConnectionsInput"
      description "Per-object connection routing, one choice per category. An omitted category keeps the stored choice, or the customer default on create"

      BillingObjectConnection::CATEGORIES.each_key do |category|
        argument category, Types::Connections::ChoiceInput, required: false
      end
    end
  end
end
