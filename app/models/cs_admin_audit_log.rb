# frozen_string_literal: true

class CsAdminAuditLog < ApplicationRecord
  # Stored as integers: new actions go at the end.
  ACTIONS = %i[
    toggle_on toggle_off org_created rollback sandbox_linked deletion_requested deletion_retried org_deactivated org_reactivated
  ].freeze
  FEATURE_TYPES = %i[premium_integration feature_flag organization].freeze
  TOGGLEABLE_FEATURE_TYPES = %w[premium_integration feature_flag].freeze

  enum :action, ACTIONS, validate: true
  enum :feature_type, FEATURE_TYPES, validate: true

  belongs_to :actor_user, class_name: "User"
  belongs_to :organization
  belongs_to :rollback_of, class_name: "CsAdminAuditLog", optional: true
  has_one :rollback, class_name: "CsAdminAuditLog", foreign_key: :rollback_of_id, inverse_of: :rollback_of

  scope :newest_first, -> { order(created_at: :desc) }

  validates :actor_email, presence: true
  validates :action, presence: true
  validates :feature_type, presence: true
  validates :feature_key, presence: true
  validates :reason, presence: true, length: {minimum: 10, maximum: 500}

  def rolled_back?
    rollback.present?
  end

  # Whether a rollback can be asked for. A sandbox's settings follow its production's, so its entries (the mirrors of
  # production's toggles) are rolled back through production's. A superseded entry still answers true: the rollback
  # refuses it then.
  def rollbackable?
    TOGGLEABLE_FEATURE_TYPES.include?(feature_type) && !rollback? && !rolled_back? && !organization.sandbox?
  end
end

# == Schema Information
#
# Table name: cs_admin_audit_logs
# Database name: primary
#
#  id              :uuid             not null, primary key
#  action          :integer          not null
#  actor_email     :string           not null
#  after_value     :boolean          not null
#  before_value    :boolean
#  feature_key     :string           not null
#  feature_type    :integer          not null
#  reason          :text             not null
#  created_at      :datetime         not null
#  updated_at      :datetime         not null
#  actor_user_id   :uuid             not null
#  batch_id        :uuid
#  organization_id :uuid             not null
#  rollback_of_id  :uuid
#
# Indexes
#
#  idx_cs_audit_actor_created                    (actor_user_id,created_at DESC)
#  idx_cs_audit_batch                            (batch_id)
#  idx_cs_audit_feature_created                  (feature_key,created_at DESC)
#  idx_cs_audit_org_created                      (organization_id,created_at DESC)
#  idx_cs_audit_unique_rollback                  (rollback_of_id) UNIQUE WHERE (rollback_of_id IS NOT NULL)
#  index_cs_admin_audit_logs_on_actor_user_id    (actor_user_id)
#  index_cs_admin_audit_logs_on_organization_id  (organization_id)
#
# Foreign Keys
#
#  fk_rails_...  (actor_user_id => users.id)
#  fk_rails_...  (organization_id => organizations.id)
#  fk_rails_...  (rollback_of_id => cs_admin_audit_logs.id)
#
