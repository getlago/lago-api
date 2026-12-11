# frozen_string_literal: true

class ScimGroupMember < ApplicationRecord
  include Discard::Model

  self.discard_column = :deleted_at

  belongs_to :organization
  belongs_to :scim_group, -> { with_discarded }
  belongs_to :membership

  default_scope -> { kept }
end

# == Schema Information
#
# Table name: scim_group_members
# Database name: primary
#
#  id              :uuid             not null, primary key
#  deleted_at      :datetime
#  created_at      :datetime         not null
#  updated_at      :datetime         not null
#  membership_id   :uuid             not null
#  organization_id :uuid             not null
#  scim_group_id   :uuid             not null
#
# Indexes
#
#  index_scim_group_members_on_membership_id    (membership_id)
#  index_scim_group_members_on_organization_id  (organization_id)
#  index_scim_group_members_uniqueness          (scim_group_id,membership_id) UNIQUE WHERE (deleted_at IS NULL)
#
# Foreign Keys
#
#  fk_rails_...                      (organization_id => organizations.id)
#  scim_group_members_membership_fk  ([membership_id, organization_id] => memberships[id, organization_id])
#  scim_group_members_scim_group_fk  ([scim_group_id, organization_id] => scim_groups[id, organization_id])
#
