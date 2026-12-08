# frozen_string_literal: true

module Api
  # permit and params.expect drop a scalar, a single object, the non-object items of a list and a non-scalar
  # attribute, so a native v2 write checks the raw shape of a list first.
  module ListShapeErrors
    private

    # An absent, null or empty list passes. Any other non-list gets value_is_invalid on field, a non-object item on
    # field[n], and a list or object attribute on field[n].<attr>. Items are params or hashes of the raw JSON body.
    def list_shape_errors(raw, field:, item_keys:)
      return if raw.nil? || raw == []
      return {field => ["value_is_invalid"]} unless raw.is_a?(Array)

      raw.each_with_index do |item, index|
        unless item.is_a?(ActionController::Parameters) || item.is_a?(Hash)
          return {BaseService::ValidationFailure.item_field(field, index, :base) => ["value_is_invalid"]}
        end

        key = item_keys.find do |item_key|
          attribute = item.is_a?(Hash) ? item[item_key.to_s] : item[item_key]
          attribute.is_a?(Array) || attribute.is_a?(Hash) || attribute.is_a?(ActionController::Parameters)
        end
        return {BaseService::ValidationFailure.item_field(field, index, key) => ["value_is_invalid"]} if key
      end

      nil
    end

    # Rails deep munge drops the null items of a JSON list, so the list is read from the raw body to refuse them at
    # their index. Yields for a body that is not JSON or does not hold the path.
    def raw_json_value(*keys)
      return yield unless request.media_type == "application/json"

      keys.reduce(ActiveSupport::JSON.decode(request.raw_post)) do |node, key|
        return yield unless node.is_a?(Hash) && node.key?(key.to_s)

        node[key.to_s]
      end
    rescue JSON::ParserError
      yield
    end
  end
end
