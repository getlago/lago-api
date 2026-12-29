# frozen_string_literal: true

class ChargeFilter < ApplicationRecord
  include PaperTrailTraceable
  include Discard::Model
  include ChargePropertiesValidation
  include FilterPrecedence

  CODE_SLUG_LIMIT = 200

  self.discard_column = :deleted_at

  belongs_to :charge, -> { with_discarded }, touch: true
  belongs_to :organization

  has_many :values, class_name: "ChargeFilterValue", dependent: :destroy
  has_many :billable_metric_filters, through: :values
  has_many :fees

  has_one :billable_metric, through: :charge

  # NOTE: Ensure filters are keeping the initial ordering
  default_scope -> { kept.order(updated_at: :asc) }

  validate :validate_properties

  # A name for a filter. Removing a value from a billable metric trims it out of every filter using it,
  # so two filters can collapse onto the same values and stop being distinguishable:
  #
  #   {region: [us], tier: [gold]}    @0.02     ->  {region: [us]}  @0.02
  #   {region: [us], tier: [silver]}  @0.015    ->  {region: [us]}  @0.015
  # The code is derived at creation and never again, which is why the
  # backfill keeps an existing one instead of recomputing it.
  def self.generate_code(values_hash)
    canonical = values_hash.sort.map { |key, values| "#{key}:#{Array(values).sort.join("+")}" }.join("|")
    "#{canonical.parameterize(separator: "_").first(CODE_SLUG_LIMIT)}_#{Digest::SHA256.hexdigest(canonical).first(8)}"
  end

  # Add a suffix if duplicated, only for new ones
  def self.unique_code_for(charge_id, base_code)
    return base_code if charge_id.nil?

    next_free_code(base_code, where(charge_id:).unscope(:order).pluck(:code).compact.to_set)
  end

  # Callers that create several filters at once hold their own set, since the codes they hand out
  # are not in the table yet
  def self.next_free_code(base_code, taken)
    return base_code unless taken.include?(base_code)

    suffix = 2
    suffix += 1 while taken.include?("#{base_code}_#{suffix}")

    "#{base_code}_#{suffix}"
  end

  # Maps the sorted values of the given filters to their id, to pair filters across two sets (a plan
  # and its override, a filter and its recreation). Many filters have no code to match on. Values
  # shared by several filters are left out, so no filter hides another. With discarded filters, a
  # live filter is keyed by its kept values and a discarded one by the values it had when discarded.
  def self.unique_ids_by_values(charge_filter_ids, with_discarded: false)
    filters = (with_discarded ? self.with_discarded : all)
      .where(id: charge_filter_ids.uniq)
      .includes(values: :billable_metric_filter)
      .to_a
    discarded_values = values_at_discard(filters.select(&:discarded?))

    filters.group_by { (it.discarded? ? discarded_values.fetch(it.id, {}) : it.to_h).transform_values(&:sort) }
      .filter_map { |values, matches| [values, matches.sole.id] if values.present? && matches.one? }
      .to_h
  end

  # A discarded filter is keyed by the value rows that were live or discarded with it: rows discarded
  # up to 1 second before the filter, as older code discarded values one by one. A row removed
  # earlier, while the filter stayed live, is left out.
  def self.values_at_discard(discarded_filters)
    return {} if discarded_filters.empty?

    discarded_at_by_id = discarded_filters.to_h { [it.id, it.deleted_at] }

    ChargeFilterValue.with_discarded
      .where(charge_filter_id: discarded_at_by_id.keys)
      .includes(:billable_metric_filter)
      .group_by(&:charge_filter_id)
      .to_h do |charge_filter_id, rows|
        window_start = discarded_at_by_id.fetch(charge_filter_id) - 1.second
        values = rows.select { it.deleted_at.nil? || it.deleted_at >= window_start }
          .each_with_object({}) { |row, result| result[row.billable_metric_filter.key] = row.values }

        [charge_filter_id, values]
      end
  end
  private_class_method :values_at_discard

  def display_name(separator: ", ")
    invoice_display_name.presence || (values.map do |value|
      next value.billable_metric_filter.key if value.values == [ChargeFilterValue::ALL_FILTER_VALUES]

      value.values
    end).flatten.join(separator)
  end

  def to_h
    @to_h ||= values_by_key(values)
  end

  def to_h_with_discarded
    @to_h_with_discarded ||= values_by_key(values.with_discarded)
  end

  def to_h_with_all_values
    @to_h_with_all_values ||= values.each_with_object({}) do |filter_value, result|
      values = filter_value.values
      values = filter_value.billable_metric_filter.values if values == [ChargeFilterValue::ALL_FILTER_VALUES]

      result[filter_value.billable_metric_filter.key] = values
    end.freeze
  end

  def assign_code!
    return if code.present?
    base_code = self.class.generate_code(values_by_key(values.reload))

    update_column(:code, self.class.unique_code_for(charge_id, base_code)) # rubocop:disable Rails/SkipsModelValidations
  end

  def pricing_group_keys
    properties["pricing_group_keys"].presence || properties["grouped_by"]
  end

  private

  def values_by_key(scope)
    scope.each_with_object({}) do |filter_value, result|
      result[filter_value.billable_metric_filter.key] = filter_value.values
    end.freeze
  end

  def validate_properties
    validate_charge_model_properties(charge&.charge_model)
  end
end

# == Schema Information
#
# Table name: charge_filters
# Database name: primary
#
#  id                   :uuid             not null, primary key
#  code                 :string
#  deleted_at           :datetime
#  invoice_display_name :string
#  properties           :jsonb            not null
#  created_at           :datetime         not null
#  updated_at           :datetime         not null
#  charge_id            :uuid             not null
#  organization_id      :uuid             not null
#
# Indexes
#
#  index_active_charge_filters                 (charge_id) WHERE (deleted_at IS NULL)
#  index_charge_filters_on_charge_id           (charge_id)
#  index_charge_filters_on_charge_id_and_code  (charge_id,code) UNIQUE WHERE (deleted_at IS NULL)
#  index_charge_filters_on_deleted_at          (deleted_at)
#  index_charge_filters_on_organization_id     (organization_id)
#
# Foreign Keys
#
#  fk_rails_...  (charge_id => charges.id)
#  fk_rails_...  (organization_id => organizations.id)
#
