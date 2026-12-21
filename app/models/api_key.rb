# frozen_string_literal: true

class ApiKey < ApplicationRecord
  include PaperTrailTraceable

  RESOURCES = %w[
    activity_log add_on analytic api_log billable_metric coupon applied_coupon credit_note customer_usage
    customer event fee invoice organization order order_form payment payment_receipt payment_request payment_method plan subscription lifetime_usage
    tax wallet wallet_transaction webhook_endpoint webhook_jwt_public_key invoice_custom_section
    billing_entity alert feature security_log quote product_category product rate_card plan_rate_card plan_wallet
    contract contract_rate_card contract_wallet usage_attribution_type x402_connection x402 attributed_usage agent_storefront agent
  ].freeze

  MODES = %w[read write].freeze

  attribute :permissions, default: -> { default_permissions }

  belongs_to :organization
  # Set on the short-lived keys minted for the AI agent, which act with the member's permissions.
  belongs_to :membership, optional: true

  default_scope { active }

  # Arel, not a SQL string: a raw string makes the query non-retryable on a dropped connection.
  scope :active, -> { where(arel_table[:expires_at].eq(nil).or(arel_table[:expires_at].gt(Time.current))) }
  scope :non_expiring, -> { where(expires_at: nil) }
  scope :with_most_permissions, -> { order(Arel.sql("(SELECT SUM(jsonb_array_length(value)) FROM jsonb_each(permissions))")).last }

  validates :value, uniqueness: true
  validates :value, presence: true, on: :update
  validates :permissions, presence: true
  validate :validate_permissions_keys_compliance
  validate :validate_permissions_values_allowed

  before_create :set_value

  def self.default_permissions
    RESOURCES.index_with { MODES.dup }
  end

  def flat_permissions
    permissions.flat_map { |resource, modes| Array(modes).map { |mode| "#{resource}:#{mode}" } }.sort
  end

  def permit?(resource, mode)
    # A member key stands in for a member of the dashboard: its permissions apply whatever the plan.
    return true unless member_key? || organization.api_permissions_enabled?

    Array(permissions[resource]).include?(mode)
  end

  def member_key?
    membership_id.present?
  end

  def expired?(time = Time.current)
    expires_at.present? && expires_at < time
  end

  private

  def validate_permissions_keys_compliance
    return unless permissions

    forbidden_permissions = permissions.keys - RESOURCES

    if forbidden_permissions.any?
      errors.add(:permissions, :forbidden_keys, keys: forbidden_permissions)
    end
  end

  def validate_permissions_values_allowed
    return unless permissions

    forbidden_values = permissions.values.flatten - MODES

    if forbidden_values.any?
      errors.add(:permissions, :forbidden_values, values: forbidden_values)
    end
  end

  def set_value
    loop do
      self.value = "#{value_prefix}#{SecureRandom.uuid}"
      break unless self.class.exists?(value:)
    end
  end

  # A self-serve key tells which environment it belongs to, so a sandbox key is never mistaken for a production one.
  # Other organizations keep bare UUIDs.
  def value_prefix
    return unless organization&.self_serve?

    organization.sandbox? ? "lago_sandbox_" : "lago_production_"
  end
end

# == Schema Information
#
# Table name: api_keys
# Database name: primary
#
#  id              :uuid             not null, primary key
#  expires_at      :datetime
#  last_used_at    :datetime
#  name            :string
#  permissions     :jsonb            not null
#  value           :string           not null
#  created_at      :datetime         not null
#  updated_at      :datetime         not null
#  membership_id   :uuid
#  organization_id :uuid             not null
#
# Indexes
#
#  index_api_keys_on_membership_id    (membership_id)
#  index_api_keys_on_organization_id  (organization_id)
#  index_api_keys_on_value            (value) UNIQUE
#
# Foreign Keys
#
#  fk_rails_...  (membership_id => memberships.id)
#  fk_rails_...  (organization_id => organizations.id)
#
