# frozen_string_literal: true

# Adds the missing cent of prepaid credit to finalized invoices of one organization
# whose wallet applied 1 cent too little before the rounding fix of
# https://github.com/getlago/lago-api/pull/5121, while the invoice total was set to 0.
# These invoices have `total_amount_cents = 0` but
# `sub_total_including_taxes_amount_cents - credit_notes_amount_cents - prepaid_credit_amount_cents = 1`.
#
# Each invoice gets a 1-cent outbound wallet transaction:
# - existing_credit: the wallet still has credit, the cent is consumed by priority. A terminated
#   wallet with credit left pays the cent from that credit too.
# - grant: the wallet has no credit left, terminated or not, a 1-cent granted inbound is created
#   first and the outbound consumes only from it.
# The invoice prepaid credit and its breakdown grow by 1 cent.
# Total, payment status and paid amount are unchanged. No webhook, activity log or
# wallet alert is sent.
# No document is regenerated: the PDF and UBL services rebuild the files from today's customer
# and billing entity data, so the issued files are kept. Regenerate one on request if needed.
# Accounting integrations are not synced again, as the sync skips an invoice it already sent:
# a corrected invoice already synced to an accounting tool is flagged `synced_to_accounting`,
# so it can be fixed there by hand.
#
# Voided invoices, other gaps, invoices paid from several wallets, without an outbound
# transaction, on a non-traceable wallet or a wallet in another currency are skipped and listed.
#
# Usage:
#   # 1. Preview (no writes):
#   lago exec api bundle exec rails migrations:prepaid_credit_rounding_correction \
#     ORGANIZATION_ID=<uuid> ISSUED_AFTER=2025-12-01 ISSUED_BEFORE=2026-03-11
#
#   # 2. Apply:
#   lago exec api bundle exec rails migrations:prepaid_credit_rounding_correction \
#     ORGANIZATION_ID=<uuid> ISSUED_AFTER=2025-12-01 ISSUED_BEFORE=2026-03-11 DRY_RUN=false
#
# Env:
#   ORGANIZATION_ID  Required. Organization whose invoices are corrected.
#   DRY_RUN          "false" to apply the correction. Default: true (report only).
#   ISSUED_AFTER     Required ISO 8601 date. Only invoices with issuing_date >= ISSUED_AFTER.
#   ISSUED_BEFORE    Required ISO 8601 date. Only invoices with issuing_date < ISSUED_BEFORE.
#                    Both bounds keep the search fast on organizations with many invoices.

class PrepaidCreditRoundingCorrection
  CORRECTION_CENTS = 1
  EXISTING_CREDIT = "existing_credit"
  GRANT = "grant"
  CORRECTION_PATHS = [EXISTING_CREDIT, GRANT].freeze
  SYNCED_TO_ACCOUNTING = "synced_to_accounting"

  def initialize(organization_id:, dry_run:, issued_before:, issued_after:)
    @organization_id = organization_id
    @dry_run = dry_run
    @issued_before = issued_before
    @issued_after = issued_after
  end

  def call
    puts "Prepaid credit rounding correction [#{dry_run ? "DRY RUN" : "LIVE"}]"

    counts = Hash.new(0)
    invoices.find_each do |invoice|
      outcome, synced = process(invoice)
      counts[outcome.start_with?("error") ? "error" : outcome] += 1
      if synced && CORRECTION_PATHS.include?(outcome)
        counts[SYNCED_TO_ACCOUNTING] += 1
        outcome = "#{outcome} #{SYNCED_TO_ACCOUNTING}"
      end
      puts "#{invoice.id} #{invoice.number} #{outcome}"
    end

    puts "Summary: #{counts.empty? ? "nothing to correct" : counts.map { |outcome, count| "#{outcome}=#{count}" }.join(", ")}"
  end

  private

  attr_reader :organization_id, :dry_run, :issued_before, :issued_after

  def invoices
    Invoice
      .where(organization_id:, status: [:finalized, :voided], total_amount_cents: 0)
      .where(issuing_date: issued_after...issued_before)
      .where("prepaid_credit_amount_cents > 0")
      .where("sub_total_including_taxes_amount_cents - credit_notes_amount_cents - prepaid_credit_amount_cents > 0")
  end

  # Returns the outcome and whether the invoice was synced to an accounting integration.
  def process(invoice)
    outcome, _wallet = classify(invoice)
    return [outcome, false] if CORRECTION_PATHS.exclude?(outcome)

    # Checked before the correction, so a failing check writes nothing and the invoice is listed again.
    synced = synced_to_accounting?(invoice)
    [dry_run ? outcome : correct(invoice), synced]
  rescue ActiveRecord::ActiveRecordError, BaseService::FailedResult, BaseLockService::FailedToAcquireLock => e
    ["error: #{e.class}: #{e.message}", false]
  end

  # Returns the outcome (a correction path or a skip reason) and the wallet to correct.
  def classify(invoice)
    return ["skipped: voided"] if invoice.voided?

    gap = invoice.sub_total_including_taxes_amount_cents -
      invoice.credit_notes_amount_cents -
      invoice.prepaid_credit_amount_cents
    return ["skipped: other_gap"] if gap != CORRECTION_CENTS

    wallet_ids = invoice.wallet_transactions.outbound.distinct.pluck(:wallet_id)
    return ["skipped: no_outbound"] if wallet_ids.empty?
    return ["skipped: several_wallets"] if wallet_ids.size > 1

    wallet = Wallet.find_by!(id: wallet_ids.first, organization_id:)
    return ["skipped: not_traceable"] unless wallet.traceable?

    if wallet.balance_currency != invoice.currency
      ["skipped: currency_mismatch"]
    else
      [credit_available?(wallet) ? EXISTING_CREDIT : GRANT, wallet]
    end
  end

  # A terminated wallet with credit left pays the cent from that credit too.
  def credit_available?(wallet)
    wallet.balance_cents >= CORRECTION_CENTS &&
      wallet.wallet_transactions.available_inbound.sum(:remaining_amount_cents) >= CORRECTION_CENTS
  end

  def synced_to_accounting?(invoice)
    invoice.integration_resources
      .where(resource_type: :invoice, organization_id:)
      .joins(:integration)
      .where(integrations: {type: Integrations::BaseIntegration::INTEGRATION_ACCOUNTING_TYPES})
      .exists?
  end

  def correct(invoice)
    outcome = nil

    ApplicationRecord.transaction do
      Customers::LockService.call(customer: invoice.customer, scope: :prepaid_credit) do
        # Re-check under the lock: the wallet may have been spent, or the invoice corrected, since the search.
        invoice.reload
        outcome, wallet = classify(invoice)
        apply_correction(invoice, wallet, outcome) if CORRECTION_PATHS.include?(outcome)
      end
    end

    outcome
  end

  def apply_correction(invoice, wallet, path)
    name = "Rounding correction #{invoice.number}"
    wallet_credit = WalletCredit.from_amount_cents(wallet:, amount_cents: CORRECTION_CENTS)

    grant = if path == GRANT
      WalletTransactions::CreateService.call!(
        wallet:,
        wallet_credit:,
        transaction_type: :inbound,
        transaction_status: :granted,
        status: :settled,
        settled_at: Time.current,
        name:
      ).wallet_transaction
    end

    outbound = WalletTransactions::CreateService.call!(
      wallet:,
      wallet_credit:,
      invoice_id: invoice.id,
      transaction_type: :outbound,
      transaction_status: :invoiced,
      status: :settled,
      settled_at: Time.current,
      name:
    ).wallet_transaction

    # Without an inbound id, the consumption follows the wallet priority.
    WalletTransactions::TrackConsumptionService.call!(
      outbound_wallet_transaction: outbound,
      inbound_wallet_transaction_id: grant&.id
    )

    update_wallet(wallet, outbound, grant)
    update_invoice(invoice, outbound)
  end

  # Mirrors Wallets::Balance::IncreaseService and DecreaseService in one update, without their
  # webhook, wallet alerts and refresh job.
  def update_wallet(wallet, outbound, grant)
    delta_cents = (grant&.amount_cents || 0) - outbound.amount_cents
    delta_credits = (grant&.credit_amount || 0) - outbound.credit_amount
    now = Time.current

    wallet.update!(
      balance_cents: wallet.balance_cents + delta_cents,
      credits_balance: wallet.credits_balance + delta_credits,
      ongoing_balance_cents: wallet.ongoing_balance_cents + delta_cents,
      credits_ongoing_balance: wallet.credits_ongoing_balance + delta_credits,
      last_balance_sync_at: now,
      consumed_credits: wallet.consumed_credits + outbound.credit_amount,
      consumed_amount_cents: wallet.consumed_amount_cents + outbound.amount_cents,
      last_consumed_credit_at: now
    )
  end

  def update_invoice(invoice, outbound)
    invoice.prepaid_credit_amount_cents += CORRECTION_CENTS

    # As in Credits::AppliedPrepaidCreditsService, an invoice without a breakdown keeps none.
    unless invoice.prepaid_granted_credit_amount_cents.nil? && invoice.prepaid_purchased_credit_amount_cents.nil?
      column = if outbound.fundings.sole.inbound_wallet_transaction.granted?
        :prepaid_granted_credit_amount_cents
      else
        :prepaid_purchased_credit_amount_cents
      end
      invoice[column] = invoice[column].to_i + CORRECTION_CENTS
    end

    invoice.save!
  end
end

namespace :migrations do
  desc "Add the missing cent of prepaid credit to finalized invoices of one organization (DRY_RUN=true by default)"
  task prepaid_credit_rounding_correction: :environment do
    organization_id = ENV["ORGANIZATION_ID"].presence
    usage = "Usage: rake migrations:prepaid_credit_rounding_correction ORGANIZATION_ID=<uuid> " \
      "ISSUED_AFTER=<date> ISSUED_BEFORE=<date> [DRY_RUN=false]"
    abort "Missing ORGANIZATION_ID\n\n#{usage}" if organization_id.blank?

    dates = %w[ISSUED_BEFORE ISSUED_AFTER].index_with do |name|
      value = ENV[name]
      abort "Missing #{name}\n\n#{usage}" if value.blank?

      begin
        Date.iso8601(value)
      rescue Date::Error
        abort "Invalid #{name}: #{value} (expected an ISO 8601 date, such as 2026-03-11)"
      end
    end

    if dates["ISSUED_AFTER"] >= dates["ISSUED_BEFORE"]
      abort "ISSUED_AFTER (#{dates["ISSUED_AFTER"]}) must be before ISSUED_BEFORE (#{dates["ISSUED_BEFORE"]})"
    end

    PrepaidCreditRoundingCorrection.new(
      organization_id:,
      dry_run: ENV.fetch("DRY_RUN", "true") != "false",
      issued_before: dates["ISSUED_BEFORE"],
      issued_after: dates["ISSUED_AFTER"]
    ).call
  end
end
