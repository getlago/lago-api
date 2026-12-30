# frozen_string_literal: true

class PaymentIntent < ApplicationRecord
  STATUSES = [:active, :expired].freeze

  attribute :expires_at, default: -> { 24.hours.from_now }

  enum :status, STATUSES

  belongs_to :invoice
  belongs_to :organization

  scope :awaiting_expiration, -> { active.where("expires_at <= ?", Time.current) }
  scope :non_expired, -> { where("expires_at > ?", Time.current) }
  # A link expired in Lago can still be open at the provider: 24 hours at Stripe, until it is deleted at Whop.
  # Older Whop links are left out.
  scope :maybe_open_at_provider, -> { active.or(expired.where(created_at: 24.hours.ago..)) }

  validates :status, :expires_at, presence: true
  validates :status, uniqueness: {scope: :invoice_id}, if: :active?

  # NOTE: also move expires_at into the past so the intent leaves the reuse window
  #       (non_expired is time-based) and a fresh intent is generated next time.
  def expire_now!
    update!(status: :expired, expires_at: Time.current)
  end
end

# == Schema Information
#
# Table name: payment_intents
# Database name: primary
#
#  id                   :uuid             not null, primary key
#  expires_at           :datetime         not null
#  payment_url          :string
#  status               :integer          default("active"), not null
#  success_redirect_url :string
#  created_at           :datetime         not null
#  updated_at           :datetime         not null
#  invoice_id           :uuid             not null
#  organization_id      :uuid             not null
#  provider_session_id  :string
#
# Indexes
#
#  index_payment_intents_on_invoice_id             (invoice_id)
#  index_payment_intents_on_invoice_id_and_status  (invoice_id,status) UNIQUE WHERE (status = 0)
#  index_payment_intents_on_organization_id        (organization_id)
#
