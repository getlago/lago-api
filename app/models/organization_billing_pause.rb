# frozen_string_literal: true

# The time a production, or a sandbox locked with it, spent deactivated. Saved when CS reactivates it: what fell due
# during the pause is never billed, and the billing clocks wait until `Organizations::ResumeBillingService` settled it.
class OrganizationBillingPause < ApplicationRecord
  belongs_to :organization

  scope :catching_up, -> { where(caught_up_at: nil) }

  validates :started_at, :ended_at, presence: true
end

# == Schema Information
#
# Table name: organization_billing_pauses
# Database name: primary
#
#  id              :uuid             not null, primary key
#  caught_up_at    :datetime
#  ended_at        :datetime         not null
#  started_at      :datetime         not null
#  created_at      :datetime         not null
#  updated_at      :datetime         not null
#  organization_id :uuid             not null
#
# Indexes
#
#  index_organization_billing_pauses_catching_up         (organization_id) WHERE (caught_up_at IS NULL)
#  index_organization_billing_pauses_on_organization_id  (organization_id)
#
# Foreign Keys
#
#  fk_rails_...  (organization_id => organizations.id)
#
