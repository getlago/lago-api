# frozen_string_literal: true

module Utils
  class Entitlement
    # Codes are saved stripped. A code that is not a string is left to the model validation.
    def self.stripped_code(code)
      code.is_a?(String) ? code.strip : code
    end

    # A hash that strong params kept (a single object, numeric keys) is refused; a blank one is ignored as before.
    def self.privileges_param_invalid?(privileges_params)
      privileges_params.present? && !privileges_params.is_a?(Array)
    end

    # Two codes are duplicates when they are equal once stripped, as they reach the same privilege.
    def self.privilege_code_is_duplicated?(privileges_params)
      !duplicated_privilege_code_index(privileges_params).nil?
    end

    # The index of the first privilege whose code, once stripped, an earlier privilege already has.
    # skip_blank leaves missing codes to the model's presence validation.
    def self.duplicated_privilege_code_index(privileges_params, skip_blank: false)
      return nil if privileges_params.blank?

      seen = Set.new
      privileges_params.index do
        code = stripped_code(it[:code])
        next false if skip_blank && code.blank?

        !seen.add?(code)
      end
    end

    # The index of the first privilege whose code is neither a String nor a Symbol, as StringValidator refuses.
    # Blank codes are left to the model's presence validation.
    def self.non_string_privilege_code_index(privileges_params)
      return nil if privileges_params.blank?

      privileges_params.index { (code = it[:code]).present? && !code.is_a?(String) && !code.is_a?(Symbol) }
    end

    # select_options only belong to the select type.
    def self.privilege_config(value_type, select_options)
      (value_type == "select") ? {"select_options" => select_options} : {}
    end

    def self.cast_value(value, type)
      return nil if value.nil?

      case type
      when "integer"
        value.to_i
      when "boolean"
        ActiveModel::Type::Boolean.new.cast(value)
      else
        value
      end
    end

    def self.same_value?(type, value1, value2)
      cast_value(value1, type) == cast_value(value2, type)
    end

    def self.convert_gql_input_to_params(entitlements)
      Array.wrap(entitlements).map do |ent|
        [
          ent.feature_code,
          ent.privileges&.map { [it.privilege_code, it.value] }.to_h
        ]
      end.to_h
    end
  end
end
