# frozen_string_literal: true

# The record of an organization's GDPR deletion, from the CS Admin request to the purge, which starts
# as soon as the billing of the organization is settled.
# It has no foreign key to organizations on purpose: it must outlive the organization row. Its columns hold ids, dates,
# counts and errors, never the organization's name, but `reason` is free text that CS Admin types and the purge keeps.
class OrganizationDeletionRequest < ApplicationRecord
  STATUSES = {pending: "pending", purging: "purging", purged: "purged", failed: "failed"}.freeze
  PENDING_PAYMENT_STATUSES = %w[pending processing].freeze
  # How long the purge can be held before the request fails. A bank debit or transfer can take weeks to settle.
  HOLD_LIMIT = 7.days
  PAYMENT_HOLD_LIMIT = 30.days
  # An older refund still unsent has lost its job: waiting for it would hold the purge forever.
  UNSENT_REFUND_WINDOW = 1.day

  enum :status, STATUSES, validate: true

  # Optional: the organization row is gone once the request is purged.
  belongs_to :organization, optional: true, inverse_of: :deletion_request
  belongs_to :requested_by_user, class_name: "User", optional: true

  validates :purge_at, :reason, presence: true
  validates :attempts, numericality: {only_integer: true, greater_than_or_equal_to: 0}

  # What holds the purge back, if anything: the terminations, their final invoices, the refunds and the payments must
  # settle first, as the purge would delete them midway. Draft invoices do not hold it, nor do failed ones, whose taxes
  # the provider rejected and which nobody can fix once the organization is closed: they are deleted with the rest.
  # An unsent refund holds it until CS Admin waives it (`refund_hold_waived_at`), as its job may never send it.
  def hold_reason
    organization_ids = [organization_id, *Organization.where(production_organization_id: organization_id).ids]

    if billing_live?(organization_ids)
      "billing_live"
    elsif contract_billing_due?(organization_ids)
      "contract_billing_due"
    elsif Invoice.where(organization_id: organization_ids, status: :generating).exists?
      "invoice_generating"
    elsif Invoice.where(organization_id: organization_ids, status: :pending).without_paused_billing.exists?
      "invoice_pending"
    elsif refund_hold_waived_at.nil? && refund_unsent?(organization_ids)
      "refund_pending"
    elsif Payment.where(organization_id: organization_ids, payable_payment_status: PENDING_PAYMENT_STATUSES).exists?
      "payment_pending"
    end
  end

  def hold_limit_passed?(reason)
    Time.current >= purge_at + ((reason == "payment_pending") ? PAYMENT_HOLD_LIMIT : HOLD_LIMIT)
  end

  private

  def billing_live?(organization_ids)
    Organizations::TerminateBillingService.live_billing.any? { it.where(organization_id: organization_ids).exists? }
  end

  # The final coverage of a terminated contract, which the hourly clocks schedule, then invoice. They skip an
  # organization whose billing is paused: waiting for them would hold its purge forever. So would the due term of a
  # canceled contract, which they never reconcile.
  def contract_billing_due?(organization_ids)
    now = Time.current

    [
      ContractRateCard.due_for_billing(now),
      ContractRateCardTerm.due_for_reconciliation(now).merge(Contract.terminated),
      Customer.with_due_billing_operations(now)
    ].any? { it.without_paused_billing.where(organization_id: organization_ids).exists? }
  end

  # A refund, such as one of the terminations, whose job has not reached the payment provider yet. Once sent, the
  # provider completes it without Lago.
  def refund_unsent?(organization_ids)
    CreditNote.finalized
      .where(organization_id: organization_ids, refund_status: :pending, created_at: (purge_at - UNSENT_REFUND_WINDOW)..)
      .where.missing(:refunds)
      .joins(:invoice).where(invoices: {payment_status: :succeeded, payment_dispute_lost_at: nil})
      .find_each.any? { sent_by_job?(it) }
  end

  # The providers `CreditNotes::CreateService#handle_refund` enqueues a job for: nothing sends the other refunds, such as
  # the one of a manual payment.
  def sent_by_job?(credit_note)
    case credit_note.invoice.refundable_payment&.payment_provider
    when PaymentProviders::StripeProvider, PaymentProviders::GocardlessProvider,
      PaymentProviders::AdyenProvider, PaymentProviders::WhopProvider
      true
    else
      false
    end
  end
end

# == Schema Information
#
# Table name: organization_deletion_requests
# Database name: primary
#
#  id                    :uuid             not null, primary key
#  attempts              :integer          default(0), not null
#  deleted_counts        :jsonb            not null
#  failed_at             :datetime
#  last_error            :jsonb
#  purge_at              :datetime         not null
#  purged_at             :datetime
#  reason                :text             not null
#  refund_hold_waived_at :datetime
#  started_at            :datetime
#  status                :enum             default("pending"), not null
#  versions_cursors      :jsonb            not null
#  created_at            :datetime         not null
#  updated_at            :datetime         not null
#  organization_id       :uuid             not null
#  requested_by_user_id  :uuid
#
# Indexes
#
#  index_organization_deletion_requests_on_organization_id       (organization_id) UNIQUE
#  index_organization_deletion_requests_on_requested_by_user_id  (requested_by_user_id)
#  index_organization_deletion_requests_on_status_and_purge_at   (status,purge_at)
#
# Foreign Keys
#
#  fk_rails_...  (requested_by_user_id => users.id)
#
