# frozen_string_literal: true

class ScimGroupRole < ApplicationRecord
  include Discard::Model

  self.discard_column = :deleted_at

  belongs_to :organization
  belongs_to :scim_group, -> { with_discarded }
  # with_discarded only so an existing row still reads its role once the role is deleted; a new or changed role must
  # be kept (validate_role_kept).
  belongs_to :role, -> { with_discarded }

  default_scope -> { kept }

  validate :validate_role_belongs_to_organization
  validate :validate_role_kept, if: -> { new_record? || will_save_change_to_role_id? }

  private

  def validate_role_belongs_to_organization
    return if role.nil?

    if role.organization_id.present? && role.organization_id != organization_id
      errors.add(:role, "invalid_value")
    end
  end

  def validate_role_kept
    errors.add(:role, "invalid_value") if role&.discarded?
  end
end

# == Schema Information
#
# Table name: scim_group_roles
# Database name: primary
#
#  id              :uuid             not null, primary key
#  deleted_at      :datetime
#  created_at      :datetime         not null
#  updated_at      :datetime         not null
#  organization_id :uuid             not null
#  role_id         :uuid             not null
#  scim_group_id   :uuid             not null
#
# Indexes
#
#  index_scim_group_roles_on_organization_id  (organization_id)
#  index_scim_group_roles_on_role_id          (role_id)
#  index_scim_group_roles_uniqueness          (scim_group_id,role_id) UNIQUE WHERE (deleted_at IS NULL)
#
# Foreign Keys
#
#  fk_rails_...                    (organization_id => organizations.id)
#  fk_rails_...                    (role_id => roles.id)
#  scim_group_roles_scim_group_fk  ([scim_group_id, organization_id] => scim_groups[id, organization_id])
#
