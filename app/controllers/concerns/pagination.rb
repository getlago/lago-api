# frozen_string_literal: true

module Pagination
  extend ActiveSupport::Concern

  # Default number of records per page
  DEFAULT_PAGE_SIZE = 100
  # Largest per_page accepted on /api/v1 lists when LAGO_API_PAGINATION_MAX_PAGE_SIZE is not a positive integer
  DEFAULT_MAX_PAGE_SIZE = 200
  # The TTL for caching the number of records
  DEFAULT_TTL = 30.minutes.freeze

  included do
    # A controller sets `self.max_page_size = n` to cap its own page size below the organization
    # or global limit.
    # rubocop:disable ThreadSafety/ClassAndModuleAttributes
    class_attribute :max_page_size, instance_writer: false
    # rubocop:enable ThreadSafety/ClassAndModuleAttributes
  end

  def pagination_metadata(records, **count_params)
    current_page = prev_page = next_page = total_pages = nil
    total_count, counted_at = _count_total(records:, **count_params) do
      if clickhouse_relation?(records)
        # Handle Clickhouse intermittent errors
        Events::Stores::Utils::ClickhouseConnection.with_retry { records.total_count }
      else
        records.total_count
      end
    end

    if total_count.positive?
      current_page = records.current_page
      total_pages = _total_pages(records, total_count)
      next_page = current_page + 1 if current_page < total_pages
      prev_page = current_page - 1 if current_page > 1
    end

    meta = {
      "current_page" => current_page.to_i,
      "next_page" => next_page,
      "prev_page" => prev_page,
      "total_pages" => total_pages.to_i,
      "total_count" => total_count
    }
    # Only lists that cache their count say when it was computed.
    meta["total_count_cached_at"] = counted_at if counted_at
    meta
  end

  private

  def page_number
    positive_integer_param(:page) || 1
  end

  # The requested page size, or the default page size within the limit when none is given.
  def page_size
    positive_integer_param(:per_page) || [default_page_size, effective_max_page_size].min
  end

  def default_page_size
    DEFAULT_PAGE_SIZE
  end

  # The instance-wide limit: LAGO_API_PAGINATION_MAX_PAGE_SIZE, or DEFAULT_MAX_PAGE_SIZE when it is not a positive integer.
  def default_max_page_size
    value = Integer(ENV["LAGO_API_PAGINATION_MAX_PAGE_SIZE"].to_s, 10, exception: false)
    value&.positive? ? value : DEFAULT_MAX_PAGE_SIZE
  end

  # Only a per_page above the limit is rejected. Any other value that is not a positive integer
  # (page=0, page=null, per_page=0) falls back to the first page or the default page size, as
  # these lists did before the limit existed: API users send such values today.
  def validate_pagination_params
    per_page = positive_integer_param(:per_page)
    return if per_page.nil? || per_page <= effective_max_page_size

    validation_errors(errors: {per_page: ["value_is_out_of_range"]})
  end

  def positive_integer_param(name)
    value = Integer(params[name].to_s, 10, exception: false)
    value if value&.positive?
  end

  # The effective page size limit of the controller: its own cap, if any, within the
  # organization or global limit.
  def effective_max_page_size
    [self.class.max_page_size, current_organization.pagination_max_page_size || default_max_page_size].compact.min
  end

  def clickhouse_relation?(records)
    records.respond_to?(:klass) && records.klass < Clickhouse::BaseRecord
  end

  # Computes total pages from the record count.
  # For kaminari collections, derives it from limit_value to avoid an extra COUNT(*) query.
  # For custom result objects (e.g. PastUsageQuery::Result), uses the precomputed value.
  def _total_pages(records, total_count)
    return records.total_pages unless records.respond_to?(:limit_value)

    (total_count.to_f / records.limit_value).ceil
  end

  # Returns the count and, when it goes through the cache, the time it was computed.
  def _count_total(records: nil, key: nil, organization_id: nil, params: nil, ttl: DEFAULT_TTL)
    # backward-compatibility: skip caching if it is not requested explicitly
    return [yield, nil] unless key && organization_id && params

    # prepare the key for caching
    hash_data = _deep_sort(params.except(:page).merge(organization_id:))
    hash = Digest::SHA256.hexdigest(hash_data.to_json)
    # Entries hold [count, counted_at]: the prefix differs from the one of the bare counts written before.
    cache_key = "pagination_count_at/#{key}/#{hash}"

    # Re-calculate on the last page because the number of records could have changed.
    # If the count is small (less than the page size), caching is useless but re-querying is acceptable.
    # A short page also re-calculates: records were removed, and the cached count would announce empty pages.
    cached_count, cached_at = Rails.cache.read(cache_key)
    return [cached_count, cached_at] if cached_count.to_i > page_size * page_number && !_short_page?(records)

    # Read before counting: a record created while a slow count runs must not look older than the count.
    counted_at = Time.current.utc.iso8601
    entry = [yield, counted_at]
    Rails.cache.write(cache_key, entry, expires_in: ttl)
    entry
  end

  # Loads the page, which the response serializes anyway: pass it the relation it renders.
  def _short_page?(records)
    !records.nil? && records.length < page_size
  end

  # Recursively converts hashes into sorted arrays of pairs
  # to ensure deterministic JSON serialization regardless of key order.
  def _deep_sort(obj)
    case obj
    when Hash, ActionController::Parameters
      obj.to_h.map { |k, v| [k.to_s, _deep_sort(v)] }.sort_by(&:first)
    when Array then obj.map { |v| _deep_sort(v) }
    else obj
    end
  end
end
