# frozen_string_literal: true

module Types
  module Admin
    # Admin-only: the reason is never shown to the organization's members or in an API error.
    class DeactivationReasonEnum < Types::BaseEnum
      graphql_name "AdminDeactivationReasonEnum"
      description "Why CS deactivated an organization"

      DESCRIPTIONS = {
        payment_overdue: "Lago bill unpaid after dunning",
        fraud: "Stolen cards, fake identity, payment fraud; locks the sandbox too",
        terms_violation: "Spam, API misuse, anything against our terms; locks the sandbox too",
        compliance: "Sanctions, KYC failure, legal request; locks the sandbox too",
        customer_request: "The customer asked to stop or close",
        other: "Anything else; a note is required"
      }.freeze

      Organization::DEACTIVATION_REASONS.each do |key, reason|
        value reason, description: DESCRIPTIONS.fetch(key)
      end
    end
  end
end
