# frozen_string_literal: true

class Role < ApplicationRecord
  include Discard::Model

  RESERVED_CODES = %w[admin finance manager].freeze
  RESERVED_NAME_FORMAT = /\A(#{RESERVED_CODES.join("|")})\z/i

  self.discard_column = :deleted_at

  belongs_to :organization, optional: true
  has_many :membership_roles
  has_many :memberships, through: :membership_roles
  has_many :active_memberships, -> { active }, through: :membership_roles, source: :membership

  default_scope -> { kept }

  scope :admins, -> { where(admin: true) }
  scope :with_code, ->(*codes) { where(code: codes) }
  scope :with_organization, ->(organization_id) { where(organization_id: [nil, organization_id]) }

  validate :validate_code_is_not_reserved, if: -> { organization_id && deleted_at.blank? }
  # Only checked when the name is set or changed, so existing roles stay valid.
  validates :name,
    format: {without: RESERVED_NAME_FORMAT, message: :taken},
    if: -> { organization_id && deleted_at.blank? && (new_record? || name_changed?) }
  validates :code,
    presence: true,
    length: {maximum: 100},
    format: {with: /\A[a-z0-9_]*\z/, allow_blank: true},
    uniqueness: {conditions: -> { where(deleted_at: nil) }, scope: :organization_id},
    if: -> { organization_id && deleted_at.blank? }
  validates :name,
    presence: true,
    length: {maximum: 100},
    if: -> { organization_id && deleted_at.blank? }
  validates :description, length: {maximum: 255}
  validates :permissions, presence: true, if: :organization_id

  # Only on create or rename, so saving an existing role never rewrites its name.
  before_validation :normalize_name, if: -> { new_record? || name_changed? }

  def permissions_hash
    Permission.permissions_hash(code).dup.tap do |h|
      permissions.each { |key| h[key] = true if h.key?(key) }
    end
  end

  private

  # Invisible characters are removed and Unicode spaces collapsed, so a name
  # like "Admin\u00A0" or "Admin\u034F" cannot slip past the reserved name check.
  def normalize_name
    self.name = name
      &.unicode_normalize(:nfkc)
      &.gsub(/\p{Default_Ignorable_Code_Point}/, "")
      &.gsub(/[[:space:]]+/, " ")
      &.strip
  end

  def validate_code_is_not_reserved
    errors.add(:code, :taken) if RESERVED_CODES.include?(code)
  end
end

# == Schema Information
#
# Table name: roles
# Database name: primary
#
#  id              :uuid             not null, primary key
#  admin           :boolean          default(FALSE), not null
#  code            :string           not null
#  deleted_at      :datetime
#  description     :string
#  name            :string           not null
#  permissions     :string           default([]), not null, is an Array
#  created_at      :datetime         not null
#  updated_at      :datetime         not null
#  organization_id :uuid
#
# Indexes
#
#  index_roles_by_code_per_organization  (organization_id NULLS FIRST,code) UNIQUE WHERE (deleted_at IS NULL)
#  index_roles_by_unique_admin           (admin) UNIQUE WHERE (admin AND (deleted_at IS NULL))
#  index_roles_on_organization_id        (organization_id)
#
