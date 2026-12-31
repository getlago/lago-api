# frozen_string_literal: true

class FeePreciseAmountsBackfill
  # Older fees defaulted to zero. A newer true-up fee can legitimately have a zero precise amount.
  CUTOFF = Time.utc(2024, 9, 6)
  BATCH_SIZE = 1_000

  def initialize(organization:, dry_run:)
    @organization = organization
    @dry_run = dry_run
  end

  def run
    puts "[#{dry_run ? "DRY RUN" : "LIVE"}] organization=#{organization.id}"

    count = 0
    each_batch do |fees|
      eligible = fees.where(amount_cents: 1.., precise_amount_cents: 0)
      count += dry_run ? preview(eligible) : backfill(eligible)
    end

    puts "#{dry_run ? "Fees to update" : "Fees updated"}: #{count}"
  end

  private

  attr_reader :organization, :dry_run

  def preview(fees)
    rows = fees.order(:created_at, :id).pluck(:id, :amount_cents, tax_amount)
    rows.each do |id, amount, tax|
      tax = tax.to_i if tax.frac.zero?
      puts "fee=#{id} precise_amount_cents=#{amount} taxes_precise_amount_cents=#{tax}"
    end
    rows.size
  end

  def backfill(fees)
    fees.update_all( # rubocop:disable Rails/SkipsModelValidations
      precise_amount_cents: Fee.arel_table[:amount_cents],
      taxes_precise_amount_cents: tax_amount,
      updated_at: Time.current
    )
  end

  def tax_amount
    precise_tax = Fee.arel_table[:taxes_precise_amount_cents]
    precise_tax.when(0).then(Fee.arel_table[:taxes_amount_cents]).else(precise_tax)
  end

  # Filtering a month of fees by precise_amount_cents timed out in production.
  # Page through all old fees using the organization index, then check amounts within each batch.
  def each_batch
    fees = organization.fees.where(created_at: ...CUTOFF)
    ordered = fees.select(:created_at, :id).order(:created_at, :id).limit(BATCH_SIZE)
    page = ordered

    loop do
      batch = page.to_a
      break if batch.empty?

      yield fees.where(id: batch.map(&:id))
      break if batch.size < BATCH_SIZE

      # Start the index scan at the last timestamp and skip IDs already seen at that time.
      last_fee = batch.last
      page = ordered.where(created_at: last_fee.created_at..)
        .where.not(created_at: last_fee.created_at, id: ..last_fee.id)
    end
  end
end

namespace :migrations do
  desc "Backfill missing precise fee amounts before 2024-09-06 UTC for ORGANIZATION_ID (dry run unless DRY_RUN=false)"
  task backfill_fee_precise_amounts: :environment do
    organization = Organization.find_by(id: ENV["ORGANIZATION_ID"])
    raise ArgumentError, "ORGANIZATION_ID must identify an existing organization" unless organization

    FeePreciseAmountsBackfill.new(organization:, dry_run: ENV["DRY_RUN"] != "false").run
  end
end
