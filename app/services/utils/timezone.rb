# frozen_string_literal: true

module Utils
  class Timezone
    def self.date_in_timezone_sql(timezone, value)
      sanitized_field_name = if value.is_a?(String)
        ActiveRecord::Base.sanitize_sql_for_conditions(value)
      else
        "'#{value}'"
      end
      quoted_timezone = ActiveRecord::Base.connection.quote(timezone)

      "(#{sanitized_field_name})::timestamptz AT TIME ZONE #{quoted_timezone}"
    end

    # The SQL twin of ContractRateCard#applicable_billing_timezone.
    def self.billing_timezone_sql
      "COALESCE(contract_rate_cards.billing_timezone, customers.timezone, billing_entities.timezone, 'UTC')"
    end

    def self.at_time_zone_sql(customer: "customers", billing_entity: "billing_entities")
      <<-SQL
        ::timestamptz AT TIME ZONE COALESCE(#{customer}.timezone, #{billing_entity}.timezone, 'UTC')
      SQL
    end
  end
end
