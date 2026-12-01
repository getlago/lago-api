# frozen_string_literal: true

# The cloud gateway's rate limiter reads this table: the tag picks the default limits it applies to the organization,
# and limits holds the overrides in the gateway's own format, empty when the defaults apply.
class RateLimiting < ApplicationRecord
  TAGS = {
    self_serve_sandbox: "self_serve_sandbox",
    self_serve_production: "self_serve_production"
  }.freeze

  enum :tag, TAGS, validate: true

  belongs_to :organization
end

# == Schema Information
#
# Table name: rate_limitings
# Database name: primary
#
#  id              :uuid             not null, primary key
#  limits          :jsonb            not null
#  tag             :enum             not null
#  created_at      :datetime         not null
#  updated_at      :datetime         not null
#  organization_id :uuid             not null
#
# Indexes
#
#  index_rate_limitings_on_organization_id  (organization_id) UNIQUE
#
# Foreign Keys
#
#  fk_rails_...  (organization_id => organizations.id)
#
