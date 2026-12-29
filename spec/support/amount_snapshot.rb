# frozen_string_literal: true

# Writes the amounts of the billing records created by each scenario example to the file named by
# LAGO_AMOUNT_SNAPSHOT, one JSON line per example, so that two branches can be compared with `diff`.
module AmountSnapshot
  MODELS = %w[
    Invoice Fee Credit Invoice::AppliedTax Fee::AppliedTax
    CreditNote CreditNoteItem CreditNote::AppliedTax WalletTransaction
    WalletTransactionConsumption Wallet AppliedCoupon
    PricingUnitUsage LifetimeUsage AppliedUsageThreshold
  ].freeze
  # Rows shown inside their parent, as nothing else names a parent the same way in two runs: ids are random
  # and draft invoices share a number.
  NESTED = {
    "Invoice" => {
      "fees" => ["Fee", :invoice_id],
      "credits" => ["Credit", :invoice_id],
      "applied_taxes" => ["Invoice::AppliedTax", :invoice_id],
      "applied_usage_thresholds" => ["AppliedUsageThreshold", :invoice_id]
    },
    "Fee" => {
      "applied_taxes" => ["Fee::AppliedTax", :fee_id],
      "pricing_unit_usages" => ["PricingUnitUsage", :fee_id]
    },
    "CreditNote" => {
      "items" => ["CreditNoteItem", :credit_note_id],
      "applied_taxes" => ["CreditNote::AppliedTax", :credit_note_id]
    },
    "Wallet" => {"wallet_transactions" => ["WalletTransaction", :wallet_id]},
    "WalletTransaction" => {
      "consumptions" => ["WalletTransactionConsumption", :inbound_wallet_transaction_id],
      "fundings" => ["WalletTransactionConsumption", :outbound_wallet_transaction_id]
    }
  }.freeze
  PRELOADS = {
    "Fee" => [
      :add_on,
      {charge: :billable_metric, fixed_charge: :add_on, charge_filter: {values: :billable_metric_filter}}
    ],
    "AppliedCoupon" => [:coupon],
    "AppliedUsageThreshold" => [:usage_threshold]
  }.freeze
  LABEL_COLUMNS = %w[
    currency status invoice_type fee_type payment_status tax_status
    credit_status refund_status transaction_type
  ].freeze
  NUMERIC_TYPES = %i[integer decimal float].freeze
  EXCLUDED_COLUMNS = %w[lock_version].freeze
  # A generated prefix ends with four characters of a random id: see Organization.document_number_prefix_for.
  GENERATED_NUMBER_PREFIX = /\A.{0,3}-[0-9A-F]{4}-/
  # Read once at load: some specs stub ENV, and a read from a hook would hit their stub.
  PATH = ENV["LAGO_AMOUNT_SNAPSHOT"].presence

  module_function

  def path
    PATH
  end

  def seed(value)
    Kernel.srand(value)
    Faker::Config.random = Random.new(value)
  end

  def columns(model)
    numeric = model.columns.select { |c| NUMERIC_TYPES.include?(c.type) && !c.name.end_with?("_id") }.map(&:name)
    # Only invoices name their currency `currency`: the other tables use `amount_currency` and similar names.
    currencies = model.column_names.select { |name| name.end_with?("_currency") }
    ((numeric + currencies + (LABEL_COLUMNS & model.column_names)).uniq - EXCLUDED_COLUMNS).sort
  end

  def scenario?(example)
    example.metadata[:file_path].include?("/spec/scenarios/")
  end

  def rows(model)
    rows_by(nil, model, model.unscoped).fetch(nil, [])
  end

  # The sorted rows for each value of the parent key. Children are loaded once for all the records.
  def rows_by(parent_key, model, relation)
    names = columns(model)
    records = load_records(model, relation)
    nested = NESTED.fetch(model.name, {}).transform_values do |(child_name, key)|
      child = child_name.constantize
      rows_by(key, child, child.unscoped.where(key => records.map(&:id)))
    end

    records.group_by { |record| parent_key && record[parent_key] }.transform_values do |group|
      group.map { |record|
        values = record.attributes.slice(*names).transform_values { |v| v.is_a?(BigDecimal) ? v.to_s("F") : v }
        values.merge(derived_values(record), nested.transform_values { |children| children.fetch(record.id, []) })
      }.sort_by(&:to_json)
    end
  end

  # A discarded charge filter keeps its values in the snapshot.
  def load_records(model, relation)
    ChargeFilterValue.unscoped { relation.preload(PRELOADS[model.name]).to_a }
  end

  def derived_values(record)
    case record
    when Fee
      # The code, group and filter tell two fees of an invoice apart when they swap their amounts.
      item = record.charge&.billable_metric || record.fixed_charge&.add_on || record.add_on
      {
        "discarded" => record.deleted_at.present?,
        "item_code" => item&.code,
        "grouped_by" => record.grouped_by,
        "charge_filter" => record.charge_filter&.values&.map { |value| [value.key, value.values] }&.sort
      }
    when LifetimeUsage
      {"discarded" => record.deleted_at.present?}
    when AppliedUsageThreshold
      {"threshold_amount_cents" => record.usage_threshold.amount_cents}
    when AppliedCoupon
      # As in AppliedCoupons::AmountService: a percentage or repeated coupon has no remaining amount.
      limited = record.once? && record.amount_cents && record.coupon&.fixed_amount?
      {"remaining_amount_cents" => (record.remaining_amount if limited)}
    else
      {}
    end
  end

  # Not in the invoice rows: which invoice gets which number can depend on the order of random ids.
  def invoice_numbers
    Invoice.unscoped.pluck(:number).map { |number| number.sub(GENERATED_NUMBER_PREFIX, "") }.sort
  end

  def line(example)
    {
      example: example.full_description,
      file: example.metadata[:file_path],
      invoice_numbers:,
      records: MODELS.index_with { |name| rows(name.constantize) }
    }.to_json
  end

  def dump(example)
    File.open(path, "a") { |f| f.puts(line(example)) }
  end
end

RSpec.configure do |config|
  # The seed is not known yet when support files load.
  config.before(:suite) do
    if AmountSnapshot.path
      File.write(AmountSnapshot.path, "")
      AmountSnapshot.seed(config.seed)
    end
  end

  # One random stream per example: an added example or random call does not shift the amounts of the others.
  config.before do |example|
    AmountSnapshot.seed(config.seed ^ Zlib.crc32(example.full_description)) if AmountSnapshot.path
  end

  config.after do |example|
    AmountSnapshot.dump(example) if AmountSnapshot.path && AmountSnapshot.scenario?(example)
  end
end
