# frozen_string_literal: true

# For the records of an organization that the billing clocks pick up.
module BillingPausable
  extend ActiveSupport::Concern

  included do
    # Leaves out what waits for the reactivation of its organization, see `Organization.billing_on_hold`.
    scope :without_paused_billing, -> { where.not(organization_id: Organization.billing_on_hold.select(:id)) }
    # For what starts new billing: also leaves out the organizations pending deletion.
    scope :open_to_new_billing, -> { where.not(organization_id: Organization.closed_to_new_billing.select(:id)) }
  end
end
