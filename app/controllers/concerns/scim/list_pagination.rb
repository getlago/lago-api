# frozen_string_literal: true

module Scim
  module ListPagination
    extend ActiveSupport::Concern

    # Applied here because Kaminari's own limit is far higher.
    MAX_COUNT = 100

    private

    # Renders one page of the relation. The block serializes a record.
    def list_response(relation, &)
      total_results = relation.count
      start_index = [integer_param(:startIndex) || 1, 1].max
      count = (integer_param(:count) || MAX_COUNT).clamp(0, MAX_COUNT)

      # An empty page is not queried: a huge startIndex would overflow the SQL OFFSET.
      records = if count.zero? || start_index > total_results
        []
      else
        relation.reorder(created_at: :asc, id: :asc).offset(start_index - 1).limit(count)
      end

      ListResponseSerializer.new(resources: records.map(&), total_results:, start_index:).serialize
    end

    # Pagination#positive_integer_param does not fit: it is page based, and rejects 0 and negative values.
    def integer_param(name)
      Integer(params[name].to_s, 10, exception: false)
    end
  end
end
