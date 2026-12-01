# frozen_string_literal: true

# An in-memory pricing input for a contract rate card segment, with an inclusive ended_at.
class BillingSegment
  include Currencies

  MICROSECOND = Rational(1, 1_000_000)
  PRORATION_RATIO_TYPE = ActiveModel::Type::Decimal.new(precision: 30, scale: 10)

  ATTRIBUTES = %w[
    organization_id customer_id contract_id contract_rate_card_id rate_card_rate_id
    rate_override_id pricing_unit_id
    rate_properties currency started_at ended_at cycle_started_at billing_at proration_ratio billable_metric_code
    units prepaid_units units_intervals
  ].freeze

  attr_accessor :organization, :customer, :contract, :contract_rate_card, :rate_card_rate,
    :rate_override, :pricing_unit, :rate_properties, :currency, :started_at, :ended_at,
    :cycle_started_at, :billing_at, :billable_metric_code, :units, :prepaid_units, :units_intervals

  attr_reader :proration_ratio

  def self.inclusive_end(instant) = instant - MICROSECOND

  def self.exclusive_end(instant) = instant + MICROSECOND

  def self.from_attributes(attributes, associations: {})
    attributes = attributes.to_h.symbolize_keys
    load = lambda do |name, &fetch|
      record = associations[name]
      (record && record.id == attributes.fetch(:"#{name}_id")) ? record : fetch.call
    end
    %i[started_at ended_at cycle_started_at billing_at].each do |name|
      attributes[name] = Time.iso8601(attributes[name]) if attributes[name].is_a?(String)
    end
    organization = load.call(:organization) { Organization.find(attributes.fetch(:organization_id)) }
    attributes[:organization] = organization
    attributes[:customer] = load.call(:customer) { organization.customers.with_discarded.find(attributes.fetch(:customer_id)) }
    attributes[:contract] = load.call(:contract) { organization.contracts.find(attributes.fetch(:contract_id)) }
    attributes[:contract_rate_card] = load.call(:contract_rate_card) do
      ContractRateCard.with_discarded.where(organization:).find(attributes.fetch(:contract_rate_card_id))
    end
    attributes[:billable_metric_code] ||= attributes[:contract_rate_card].rate_card.product.billable_metric&.code
    if attributes[:rate_card_rate_id]
      attributes[:rate_card_rate] = load.call(:rate_card_rate) { organization.rate_card_rates.with_discarded.find(attributes[:rate_card_rate_id]) }
    end
    if attributes[:rate_override_id]
      attributes[:rate_override] = load.call(:rate_override) { RateOverride.with_discarded.where(organization:).find(attributes[:rate_override_id]) }
    end
    if attributes[:pricing_unit_id]
      attributes[:pricing_unit] = load.call(:pricing_unit) { organization.pricing_units.find(attributes[:pricing_unit_id]) }
    end

    new(attributes)
  end

  def initialize(attributes = {})
    values = attributes.to_h.symbolize_keys
    ATTRIBUTES.each do |name|
      instance_variable_set("@#{name}", values[name.to_sym]) if name.end_with?("_id")
    end
    %i[organization customer contract contract_rate_card rate_card_rate rate_override pricing_unit
      rate_properties currency started_at ended_at cycle_started_at billing_at proration_ratio billable_metric_code
      units prepaid_units units_intervals].each do |attribute|
      public_send("#{attribute}=", values[attribute]) if values.key?(attribute)
    end
  end

  %i[organization customer contract contract_rate_card rate_card_rate rate_override pricing_unit].each do |association|
    define_method("#{association}_id") do
      instance_variable_get("@#{association}_id") || public_send(association)&.id
    end
  end

  def proration_ratio=(value)
    @proration_ratio = PRORATION_RATIO_TYPE.cast(value)
  end

  def attributes
    ATTRIBUTES.index_with { |name| public_send(name) }
  end

  def as_json(options = nil)
    attributes.merge(%w[started_at ended_at cycle_started_at billing_at].index_with do |name|
      public_send(name)&.iso8601(6)
    end).as_json(options)
  end

  # The effective pricing rate, unlike a raw segment's base catalog rate.
  def rate
    rate_override || rate_card_rate
  end

  def recurring_advance_invoiceable?
    card = contract_rate_card.rate_card
    product = card.product
    metric = product.billable_metric
    card.advance? && product.metered? && card.display_on_invoice? && metric&.recurring?
  end

  def target_key
    "contract-#{contract_id}-#{contract_rate_card.product.target_key}"
  end

  def empty_product_filter
    ProductFilter.new(organization:, product: contract_rate_card.rate_card.product)
  end

  # The product filters a card of the contract prices during the segment, each with the windows it
  # prices them in (Contract#priced_product_filters). The segment's own card prices its filter over
  # the whole segment.
  def priced_product_filters
    @priced_product_filters ||= begin
      priced = contract.priced_product_filters(product_id:, started_at:, ended_at:)
      own_filter_id = contract_rate_card.rate_card.product_filter_id
      whole_segment = [[started_at, nil]].freeze

      if own_filter_id.nil? || priced[own_filter_id] == whole_segment
        priced
      else
        priced.merge(own_filter_id => whole_segment).freeze
      end
    end
  end

  # The filters priced at the segment's end, as recurring aggregations rank them.
  def priced_product_filter_ids
    priced_product_filters.filter_map { |filter_id, windows| filter_id if windows.last.last.nil? }
  end

  def product_filter_pricing_changes?
    contract.product_filter_pricing_changes?(product_id:, started_at:, ended_at:)
  end

  def duration_in_days
    exclusive_end = BillingSegment.exclusive_end(ended_at.floor(6))
    Billing::Days.between(started_at, exclusive_end, timezone: billing_timezone)
  end

  def elapsed_period_ratio(at: Time.current)
    timezone = billing_timezone
    Billing::ElapsedPeriodRatio.calculate(
      from_date: started_at.in_time_zone(timezone).to_date,
      to_date: ended_at.in_time_zone(timezone).to_date,
      current_date: at.in_time_zone(timezone).to_date,
      duration_in_days:
    )
  end

  # The card's calendar, so proration agrees with the coverage its schedule built.
  def billing_timezone
    contract_rate_card.applicable_billing_timezone
  end

  def product_id
    contract_rate_card.rate_card.product_id
  end

  def pricing_unit_conversion_rate
    rate_override ? rate_override.pricing_unit_conversion_rate : rate_card_rate.applied_pricing_unit_conversion_rate
  end

  def min_amount_cents
    rate_override ? rate_override.min_amount_cents : rate_card_rate.min_amount_cents
  end

  def prorated_min_amount_cents
    minimum = min_amount_cents.to_d * proration_ratio
    if pricing_unit
      minimum / Money::Currency.new(currency).subunit_to_unit /
        pricing_unit_conversion_rate * pricing_unit.subunit_to_unit.to_d
    else
      minimum
    end
  end
end
