# frozen_string_literal: true

# Soft-deletes the product catalog of one organization, so that a test organization can create it again with the
# same codes: v2 plans, rate cards, products with their filters, billable metrics and features.
#
# The API refuses to delete what a contract used, even a terminated one. This task does it once every contract is
# over and billed, and stops otherwise. No row is erased: customers, contracts and invoices stay, and still read the
# plans and rate cards they were billed with. The entitlements of the contracts go with their features, as when a
# feature is deleted. Product categories stay. No webhook is sent.
#
# It can run again after each test cycle. No one should use the organization while it runs.
#
# Usage:
#   # 1. Preview (no writes):
#   lago exec api bundle exec rails product_catalog:reset ORGANIZATION_ID=<uuid>
#
#   # 2. Apply. ORGANIZATION_NAME must be the exact name shown by the preview:
#   lago exec api bundle exec rails product_catalog:reset ORGANIZATION_ID=<uuid> ORGANIZATION_NAME="<name>" DRY_RUN=false
class ProductCatalogReset
  Report = Data.define(:blockers, :records)

  # What the task deletes and lists one by one. The rows below them are deleted without being listed.
  LISTED = {
    "plan" => "CatalogPlan",
    "rate_card" => "RateCard",
    "product" => "Product",
    "product_filter" => "ProductFilter",
    "billable_metric" => "BillableMetric",
    "feature" => "Entitlement::Feature"
  }.freeze

  def self.call(...) = new(...).call

  def initialize(organization:, dry_run: true)
    @organization = organization
    @dry_run = dry_run
  end

  def call
    report = ActiveRecord::Base.transaction do
      lock_catalog unless dry_run
      blockers = find_blockers
      records = LISTED.transform_values { |model| kept(model.constantize).order(:code, :id).pluck(:code, :id) }
      discard_catalog if !dry_run && blockers.empty?

      Report.new(blockers:, records:)
    end

    expire_metric_cache(report) if !dry_run && report.blockers.empty?
    report
  end

  private

  attr_reader :organization, :dry_run

  # The default scope of some models sorts their rows, which an update of all of them doesn't need.
  def kept(model) = model.where(organization_id: organization.id).unscope(:order)

  # A contract being created on a plan or a card is waited for, so the checks see it.
  def lock_catalog
    [CatalogPlan, RateCard].each { |model| kept(model).order(:id).lock.pluck(:id) }
  end

  def find_blockers
    contracts = Contract.where(organization_id: organization.id)
    unbilled = contracts.terminated.find_each.reject(&:billing_finished?)
    plans_count = organization.plans.count

    [].tap do |blockers|
      blockers << "#{contracts.live.count} contracts are draft, pending or active" if contracts.live.exists?
      # Their last invoices still need the rates.
      blockers << "#{unbilled.size} terminated contracts are not fully billed: #{unbilled.first(10).map(&:id).join(", ")}" if unbilled.any?
      # Deleting a metric or a feature would also change what the subscriptions of these plans bill and grant.
      blockers << "#{plans_count} v1 plans exist" if plans_count.positive?
    end
  end

  def discard_catalog
    plan_phases = kept(RatePhase).where.not(plan_rate_card_id: nil)

    [
      kept(RateOverride).where(id: plan_phases.select(:rate_override_id)),
      plan_phases,
      kept(PlanRateCard),
      kept(PlanWalletCreditAllocation),
      kept(PlanWallet),
      kept(Entitlement::EntitlementValue),
      kept(Entitlement::Entitlement),
      kept(Entitlement::SubscriptionFeatureRemoval),
      kept(Entitlement::Privilege),
      kept(UsageMonitoring::ContractAlert).where.not(product_id: nil),
      kept(UsageMonitoring::Alert).where.not(billable_metric_id: nil),
      kept(RateCardRate),
      # Not the values of the product filters: the fees of past invoices still show them.
      kept(BillableMetricFilter),
      *LISTED.values.map { kept(it.constantize) }
    ].each { discard(it) }
  end

  def discard(relation)
    relation.update_all(deleted_at: now, updated_at: now) # rubocop:disable Rails/SkipsModelValidations
  end

  def now = @now ||= Time.current

  def expire_metric_cache(report)
    report.records.fetch("billable_metric").each do |code, _id|
      BillableMetrics::ExpressionCacheService.expire_cache(organization.id, code)
    end
  end
end

namespace :product_catalog do
  desc "Soft-delete the v2 plans, rate cards, products, billable metrics and features of the test organization " \
    "ORGANIZATION_ID, once all its contracts are over. Dry run unless DRY_RUN=false, which needs ORGANIZATION_NAME."
  task reset: :environment do
    dry_run = ENV.fetch("DRY_RUN", "true") != "false"
    mode = dry_run ? "DRY RUN" : "LIVE"
    organization = Organization.find_by(id: ENV["ORGANIZATION_ID"].presence)

    abort "ORGANIZATION_ID is missing or unknown." unless organization
    unless dry_run || ENV["ORGANIZATION_NAME"] == organization.name
      abort "ORGANIZATION_NAME must be the name of the organization to reset: #{organization.name}"
    end

    puts "Resetting the product catalog of #{organization.name} (#{organization.id}) [#{mode}]..."

    report = ProductCatalogReset.call(organization:, dry_run:)

    report.records.each do |type, records|
      records.each { |code, id| puts "  #{type} code=#{code} id=#{id}" }
    end

    counts = report.records.map { |type, records| "#{type}=#{records.size}" }.join(" ")
    if report.blockers.any?
      report.blockers.each { puts "  BLOCKED: #{it}" }
      abort "Nothing deleted [#{mode}]. Found: #{counts}."
    end

    puts "Done [#{mode}]. #{dry_run ? "To delete" : "Deleted"}: #{counts}."
  end
end
