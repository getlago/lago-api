# frozen_string_literal: true

# One-off: a customer that moved to another Stripe connection keeps the funding instructions section of the old
# account, because the sync skips a customer whose section is attached. For each section older than the customer's
# kept Stripe connection paying by customer_balance, it discards the section and re-runs the sync, which creates a new
# one from the current account. Dry run by default: nothing is discarded or enqueued.
class RefreshStaleFundingInstructionsSections
  # Mirrors PaymentProviderCustomers::Stripe::SyncFundingInstructionsService#funding_type_payload
  SUPPORTED_CURRENCIES = %w[eur usd gbp jpy mxn].freeze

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
    code_prefix = InvoiceCustomSection.sanitize_sql_like("funding_instructions_")
    scope = InvoiceCustomSection.section_type_system_generated.where("code LIKE ?", "#{code_prefix}%")

    if organization_id.present?
      scope.where(organization_id:)
    else
      scope
    end
  end

  def process(section)
    customer, stripe_customer = stale_match(section)
    return unless customer

    reason = skip_reason(customer, stripe_customer)
    if reason
      entry(section, stripe_customer, status: :skipped, reason:)
    elsif dry_run
      entry(section, stripe_customer, status: :would_refresh)
    else
      refresh(section, stripe_customer)
    end
  end

  # The :funding_instructions lock is the one the sync takes, so a running sync cannot attach the old section again
  def refresh(section, stripe_customer)
    Customers::LockService.call!(customer: stripe_customer.customer, scope: :funding_instructions) do
      locked_section = InvoiceCustomSection.find_by(id: section.id)
      customer, locked_stripe_customer = locked_section && stale_match(locked_section)
      next entry(section, stripe_customer, status: :skipped, reason: :no_longer_stale) unless customer

      reason = skip_reason(customer, locked_stripe_customer)
      next entry(section, locked_stripe_customer, status: :skipped, reason:) if reason

      InvoiceCustomSections::DestroyService.call!(invoice_custom_section: locked_section)
      PaymentProviderCustomers::StripeSyncFundingInstructionsJob.perform_after_commit(locked_stripe_customer)
      entry(section, locked_stripe_customer, status: :refreshed)
    end.value
  rescue BaseService::FailedResult, BaseLockService::FailedToAcquireLock => e
    entry(section, stripe_customer, status: :failed, reason: e.message)
  end

  # The attached customer the section was generated for, and its kept connection when created after the section.
  # A customer has at most one kept Stripe connection (unique index on customer_id and type).
  def stale_match(section)
    attached_customer_ids = Customer::AppliedInvoiceCustomSection.where(invoice_custom_section_id: section.id).select(:customer_id)
    customer = Customer.where(organization_id: section.organization_id, id: attached_customer_ids)
      .find { PaymentProviderCustomers::Stripe::SyncFundingInstructionsService.section_code(it) == section.code }
    return unless customer

    stripe_customer = PaymentProviderCustomers::StripeCustomer.find_by(organization_id: customer.organization_id, customer_id: customer.id)
    [customer, stripe_customer] if stripe_customer&.funding_instructions_syncable? && stripe_customer.created_at > section.created_at
  end

  # The checks the sync would fail on
  def skip_reason(customer, stripe_customer)
    payment_provider = stripe_customer.payment_provider
    currency = (customer.currency || customer.organization.default_currency).downcase

    if payment_provider.nil?
      :no_payment_provider
    elsif payment_provider.code != customer.payment_provider_code
      :payment_provider_mismatch
    elsif SUPPORTED_CURRENCIES.exclude?(currency)
      :unsupported_currency
    elsif currency == "eur" && !supported_eu_country?(customer)
      :unsupported_country
    end
  end

  def supported_eu_country?(customer)
    countries = [customer.country, customer.billing_entity.country].compact.map(&:upcase)
    countries.intersect?(PaymentProviders::StripeProvider::SUPPORTED_EU_BANK_TRANSFER_COUNTRIES)
  end

  def entry(section, stripe_customer, status:, reason: nil)
    {
      organization_id: section.organization_id,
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

    labels = {would_refresh: "would discard and resync", refreshed: "discarded, sync enqueued"}
    report.each do |entry|
      status = labels[entry[:status]] || "#{entry[:status]} (#{entry[:reason]})"
      puts "  organization=#{entry[:organization_id]} customer=#{entry[:customer_id]} section=#{entry[:section_id]} " \
        "connection=#{entry[:stripe_customer_id]} #{status}"
    end

    totals = report.map { it[:status] }.tally.map { |status, count| "#{status}=#{count}" }.join(" ")
    puts "Done [#{mode}]. Sections listed: #{report.size}."
    puts "  Totals by status: #{totals}"
  end
end
