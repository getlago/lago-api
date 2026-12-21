# frozen_string_literal: true

class ScimIdentity < ApplicationRecord
  include Discard::Model

  RESOURCE_TYPES = {
    user: "user",
    group: "group"
  }.freeze

  self.discard_column = :deleted_at

  enum :resource_type, RESOURCE_TYPES, prefix: true, validate: true

  belongs_to :organization

  default_scope -> { kept }

  # resource_id has no foreign key: it is a membership id when resource_type is user, and a scim_group id when it is
  # group. Both belong to the identity's organization.
  validates :resource_id, presence: true
end

# == Schema Information
#
# Table name: scim_identities
# Database name: primary
#
#  id              :uuid             not null, primary key
#  deleted_at      :datetime
#  raw_payload     :jsonb            not null
#  resource_type   :enum             not null
#  scim_user_name  :string
#  created_at      :datetime         not null
#  updated_at      :datetime         not null
#  external_id     :string
#  organization_id :uuid             not null
#  resource_id     :uuid             not null
#
# Indexes
#
#  index_scim_identities_on_external_id      (organization_id,resource_type,external_id) UNIQUE WHERE (deleted_at IS NULL)
#  index_scim_identities_on_organization_id  (organization_id)
#  index_scim_identities_on_resource_id      (organization_id,resource_type,resource_id) UNIQUE WHERE (deleted_at IS NULL)
#  index_scim_identities_on_scim_user_name   (organization_id, resource_type, lower((scim_user_name)::text)) UNIQUE WHERE ((deleted_at IS NULL) AND (scim_user_name IS NOT NULL))
#
# Foreign Keys
#
#  fk_rails_...  (organization_id => organizations.id)
#
