# frozen_string_literal: true

# One-off: a customer that moved to another Stripe connection keeps the funding instructions section of the old
# account, because the sync skips a customer whose section is attached and reuses a kept section with the same code.
# For each section older than the customer's kept Stripe connection, it discards the section and, when the connection
# pays by customer_balance, re-runs the sync, which creates a new one from the current account. Dry run by default:
# nothing is discarded or enqueued.
class RefreshStaleFundingInstructionsSections
  SECTION_CODE_PREFIX = "funding_instructions_"

  Match = Data.define(:customer, :stripe_customer, :attached)

  def self.call(...) = new(...).call

  def initialize(organization_id: nil, dry_run: true)
    @organization_id = organization_id
    @dry_run = dry_run
  end

  # One entry per stale section, with its status and the skip or failure reason
  def call
    candidate_sections.find_each.filter_map { process(it) }
  end

  private

  attr_reader :organization_id, :dry_run

  def candidate_sections
    code_prefix = InvoiceCustomSection.sanitize_sql_like(SECTION_CODE_PREFIX)
    scope = InvoiceCustomSection.section_type_system_generated.where("code LIKE ?", "#{code_prefix}%")

    if organization_id.present?
      scope.where(organization_id:)
    else
      scope
    end
  end

  def process(section)
    match = stale_match(section)
    return unless match

    action = action_for(match)
    if action[:status] == :skipped || dry_run
      entry(section, match.stripe_customer, **action)
    else
      refresh(section, match.stripe_customer)
    end
  end

  # A detached section is not shown on invoices, so it is discarded even when the sync cannot replace it: the next
  # sync would attach it again. An attached one is kept until the sync can replace it.
  def action_for(match)
    syncable = match.stripe_customer.funding_instructions_syncable?
    reason = skip_reason(match.customer, match.stripe_customer) if syncable

    if syncable && reason.nil?
      {status: dry_run ? :would_refresh : :refreshed}
    elsif match.attached
      {status: :skipped, reason:}
    else
      {status: dry_run ? :would_discard : :discarded, reason:}
    end
  end

  # The :funding_instructions lock is the one the sync takes, so a running sync cannot attach the old section again
  def refresh(section, stripe_customer)
    Customers::LockService.call!(customer: stripe_customer.customer, scope: :funding_instructions) do
      locked_section = InvoiceCustomSection.find_by(id: section.id)
      match = locked_section && stale_match(locked_section)
      next entry(section, stripe_customer, status: :skipped, reason: :no_longer_stale) unless match

      action = action_for(match)
      next entry(section, match.stripe_customer, **action) if action[:status] == :skipped

      InvoiceCustomSections::DestroyService.call!(invoice_custom_section: locked_section)
      if action[:status] == :refreshed
        PaymentProviderCustomers::StripeSyncFundingInstructionsJob.perform_after_commit(match.stripe_customer)
      end
      entry(section, match.stripe_customer, **action)
    end.value
  rescue BaseService::FailedResult, BaseLockService::FailedToAcquireLock => e
    entry(section, stripe_customer, status: :failed, reason: e.message)
  end

  # The customer the section was generated for (from its code), and its kept connection when created after the section.
  # A customer has at most one kept Stripe connection (unique index on customer_id and type). A section attached to the
  # customer is stale only when the sync can replace it; a detached one would be reattached by the next sync.
  def stale_match(section)
    customer_id = section.code.delete_prefix(SECTION_CODE_PREFIX)
    customer = Customer.find_by(organization_id: section.organization_id, id: customer_id)
    return unless customer && sync_service.section_code(customer) == section.code

    stripe_customer = PaymentProviderCustomers::StripeCustomer.find_by(organization_id: customer.organization_id, customer_id: customer.id)
    return unless stripe_customer && stripe_customer.created_at > section.created_at

    attached = Customer::AppliedInvoiceCustomSection.exists?(customer_id: customer.id, invoice_custom_section_id: section.id)
    return if attached && !stripe_customer.funding_instructions_syncable?

    Match.new(customer:, stripe_customer:, attached:)
  end

  # Cases where the sync would fail, call the wrong Stripe account or change the customer's settings
  def skip_reason(customer, stripe_customer)
    payment_provider = stripe_customer.payment_provider
    currency = (customer.currency || customer.organization.default_currency).downcase

    if customer.payment_provider != "stripe"
      :not_paying_through_stripe
    elsif customer.skip_invoice_custom_sections
      # The sync attaches the section with skip_invoice_custom_sections false, which would undo the customer's choice
      :skips_invoice_custom_sections
    elsif payment_provider.nil?
      :no_payment_provider
    elsif payment_provider.code != customer.payment_provider_code
      # The sync uses the connection's account, which is not the one the customer pays through
      :payment_provider_mismatch
    elsif !sync_service.supported_currency?(currency)
      :unsupported_currency
    elsif currency == "eur" && !sync_service.eu_bank_transfer_country(customer)
      :unsupported_country
    end
  end

  def sync_service = PaymentProviderCustomers::Stripe::SyncFundingInstructionsService

  def entry(section, stripe_customer, status:, reason: nil)
    {
      organization_id: section.organization_id,
      organization_name: section.organization.name,
      customer_id: stripe_customer.customer_id,
      section_id: section.id,
      stripe_customer_id: stripe_customer.id,
      status:,
      reason:
    }
  end
end

namespace :migrations do
  desc "Discard the funding instructions sections left stale by a Stripe connection switch and re-run the sync. " \
    "Dry run unless DRY_RUN=false. ORGANIZATION_ID limits the run to one organization."
  task refresh_stale_funding_instructions_sections: :environment do
    dry_run = ENV.fetch("DRY_RUN", "true") != "false"
    mode = dry_run ? "DRY RUN" : "LIVE"
    organization_id = ENV["ORGANIZATION_ID"].presence

    puts "Refreshing stale funding instructions sections [#{mode}] (organization: #{organization_id || "all"})..."

    report = RefreshStaleFundingInstructionsSections.call(organization_id:, dry_run:)

    labels = {
      would_refresh: "would discard and resync", refreshed: "discarded, sync enqueued",
      would_discard: "would discard, no sync", discarded: "discarded, no sync"
    }
    report.each do |entry|
      status = labels[entry[:status]] || entry[:status].to_s
      status += " (#{entry[:reason]})" if entry[:reason]
      puts "  organization=#{entry[:organization_id]} organization_name=#{entry[:organization_name].inspect} " \
        "customer=#{entry[:customer_id]} section=#{entry[:section_id]} connection=#{entry[:stripe_customer_id]} #{status}"
    end

    totals = report.map { it[:status] }.tally.map { |status, count| "#{status}=#{count}" }.join(" ")
    puts "Done [#{mode}]. Sections listed: #{report.size}."
    puts "  Totals by status: #{totals}"
  end
end
