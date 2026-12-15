# frozen_string_literal: true

class ScimGroup < ApplicationRecord
  include Discard::Model

  self.discard_column = :deleted_at

  belongs_to :organization

  has_many :scim_group_members
  has_many :scim_group_roles

  default_scope -> { kept }

  validates :display_name, presence: true
end

# == Schema Information
#
# Table name: scim_groups
# Database name: primary
#
#  id              :uuid             not null, primary key
#  deleted_at      :datetime
#  display_name    :string           not null
#  created_at      :datetime         not null
#  updated_at      :datetime         not null
#  organization_id :uuid             not null
#
# Indexes
#
#  index_scim_groups_by_id_and_organization  (id,organization_id) UNIQUE
#  index_scim_groups_on_organization_id      (organization_id)
#
# Foreign Keys
#
#  fk_rails_...  (organization_id => organizations.id)
#
