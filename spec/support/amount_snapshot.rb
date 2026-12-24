# frozen_string_literal: true

# Writes the amounts of the billing records created by each scenario example to the file named by
# LAGO_AMOUNT_SNAPSHOT, one JSON line per example, so that two branches can be compared with `diff`.
module AmountSnapshot
  MODELS = %w[
    Invoice Fee Credit Invoice::AppliedTax Fee::AppliedTax
    CreditNote CreditNoteItem CreditNote::AppliedTax WalletTransaction
    WalletTransactionConsumption Wallet AppliedCoupon
  ].freeze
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

  def rows(model, records = model.unscoped)
    names = columns(model)
    records.map { |record|
      values = record.attributes.slice(*names).transform_values { |v| v.is_a?(BigDecimal) ? v.to_s("F") : v }
      values.merge(derived_values(record))
    }.sort_by(&:to_json)
  end

  def derived_values(record)
    case record
    when Invoice
      # Nested, as nothing else names an invoice the same way in two runs: ids are random and drafts share a number.
      {"fees" => rows(Fee, Fee.unscoped.where(invoice_id: record.id))}
    when Fee
      # The code tells two fees of an invoice apart when they swap their amounts.
      item = record.charge&.billable_metric || record.fixed_charge&.add_on
      {"discarded" => record.deleted_at.present?, "item_code" => item&.code}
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
