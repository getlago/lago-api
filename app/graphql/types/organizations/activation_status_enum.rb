# frozen_string_literal: true

module Types
  module Organizations
    class ActivationStatusEnum < Types::BaseEnum
      graphql_name "OrganizationActivationStatusEnum"
      description "Whether an organization is open, waiting for a payment method, or deactivated by Lago"

      DESCRIPTIONS = {
        pending_payment_method: "Waiting for a payment method before it opens",
        active: "Open",
        deactivated: "Deactivated by Lago"
      }.freeze

      Organization::ACTIVATION_STATUSES.each do |key, status|
        value status, description: DESCRIPTIONS.fetch(key)
      end
    end
  end
end
