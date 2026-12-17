# frozen_string_literal: true

require "json"

class ContractRateCardTimezonesBackfill
  class UnresolvedCard < StandardError; end

  def initialize(organization_id:, mapping_file:, dry_run:)
    unless organization_id&.match?(BaseQuery::UUID_REGEX) && Organization.exists?(organization_id)
      raise ArgumentError, "ORGANIZATION_ID must identify an existing organization"
    end
    raise ArgumentError, "MAPPING_FILE is required with DRY_RUN=false" if !dry_run && mapping_file.blank?

    @organization_id = organization_id
    @dry_run = dry_run
    @mapping = mapping_file.present? ? read_mapping(mapping_file) : {}
  end

  def run
    unresolved = 0
    cards.find_each do |card|
      timezone = mapping[card.id]
      if timezone
        puts report_mapping(card, timezone)
      elsif card.billing_timezone.nil?
        history = operations(card).exists? || Fee.with_discarded.where(organization_id:, contract_rate_card_id: card.id).exists?
        puts "UNRESOLVED card=#{card.id} billable_history=#{history ? "yes" : "no"}: no approved mapping"
      end
    rescue UnresolvedCard, BaseLockService::FailedToAcquireLock => error
      unresolved += 1
      puts "BLOCKED card=#{card.id}: #{error.message}"
    end
    raise UnresolvedCard, "#{unresolved} mapped cards require manual review" if unresolved.positive?
  end

  private

  attr_reader :organization_id, :dry_run, :mapping

  def cards
    ContractRateCard.with_discarded.where(organization_id:)
  end

  def operations(card)
    BillingOperation.where(organization_id:, contract_rate_card_id: card.id)
  end

  def read_mapping(path)
    entries = JSON.parse(File.read(path), allow_duplicate_key: false)
    unless entries.is_a?(Hash) && entries.keys.all? { it.match?(BaseQuery::UUID_REGEX) }
      raise ArgumentError, "MAPPING_FILE must be a JSON object mapping card UUIDs to timezones"
    end

    normalized = entries.transform_keys(&:downcase)
    raise ArgumentError, "MAPPING_FILE contains duplicate card IDs" if normalized.size != entries.size

    unknown_ids = normalized.keys - cards.where(id: normalized.keys).pluck(:id)
    if unknown_ids.any?
      raise ArgumentError, "Mapped cards not found in ORGANIZATION_ID: #{unknown_ids.join(", ")}"
    end

    validator = TimezoneValidator.new(attributes: [:billing_timezone])
    normalized.each do |id, timezone|
      card = ContractRateCard.new
      validator.validate_each(card, :billing_timezone, timezone)
      unless card.errors.empty? && ActiveSupport::TimeZone[timezone]
        raise ArgumentError, "Invalid or unsupported billing timezone for card #{id}"
      end
    end
    normalized
  end

  def report_mapping(card, timezone)
    customer_id = Contract.where(organization_id:, id: card.contract_id).pick(:customer_id)
    raise UnresolvedCard, "card has no customer through a contract in this organization" unless customer_id

    if dry_run
      backfill(card, timezone)
    else
      Customers::LockService.call!(customer_id:, scope: :billing_schedule) do
        backfill(cards.lock.find(card.id), timezone)
      end.value
    end
  end

  def backfill(card, timezone)
    if card.billing_timezone
      if card.billing_timezone != timezone
        raise UnresolvedCard, "timezone conflict (stored=#{card.billing_timezone}, mapped=#{timezone})"
      end

      return "SKIP card=#{card.id} timezone=#{timezone}: already set"
    end

    check_saved_cycle_starts!(card, timezone)
    return "DRY RUN card=#{card.id} timezone=#{timezone}" if dry_run

    # Keep timestamps and billing state intact, and bypass uniqueness checks against kept replacements.
    # rubocop:disable Rails/SkipsModelValidations, Lago/UpdateAllUpdatedAt
    cards.where(id: card.id, billing_timezone: nil).update_all(billing_timezone: timezone)
    # rubocop:enable Rails/SkipsModelValidations, Lago/UpdateAllUpdatedAt
    "BACKFILL card=#{card.id} timezone=#{timezone}"
  end

  def check_saved_cycle_starts!(card, timezone)
    operations(card).select(:id, :action_type, :reason, :target_cycle_started_at).find_each do |operation|
      unless BillingOperation::ACTION_TYPES.value?(operation.action_type) && operation.reason && !operation.late_payment?
        raise UnresolvedCard, "unsupported historical operation #{operation.id}"
      end

      local_start = operation.target_cycle_started_at&.in_time_zone(timezone)
      unless local_start && local_start == local_start.beginning_of_day
        raise UnresolvedCard, "operation #{operation.id} target cycle does not match the mapped local start of day"
      end
    end
  end
end

namespace :migrations do
  desc "Inventory or backfill legacy contract rate card timezones (ORGANIZATION_ID, optional MAPPING_FILE, DRY_RUN=true by default)"
  # With ORGANIZATION_ID alone, lists unresolved cards in that tenant, including discarded cards.
  # billable_history reports saved operations and directly linked fees, including discarded fees.
  # MAPPING_FILE is a JSON object {"<card UUID>": "<supported IANA timezone>"} of explicitly approved mappings.
  # Review historical evidence, saved UTC coverage, pending work, fees, draft invoices and queued work before approving.
  # Coordinate workers outside the billing-schedule lock before applying.
  # Saved cycle starts are only a sanity check; unmapped or unverifiable cards must remain unresolved.
  # Set DRY_RUN=false with the reviewed mapping to write only billing_timezone, never billing state.
  task contract_rate_card_timezones: :environment do
    ContractRateCardTimezonesBackfill.new(
      organization_id: ENV["ORGANIZATION_ID"],
      mapping_file: ENV["MAPPING_FILE"],
      dry_run: ENV.fetch("DRY_RUN", "true") != "false"
    ).run
  end
end
