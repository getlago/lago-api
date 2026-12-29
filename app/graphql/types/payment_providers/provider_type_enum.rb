# frozen_string_literal: true

module Types
  module PaymentProviders
    class ProviderTypeEnum < Types::BaseEnum
      graphql_name "ProviderTypeEnum"

      Customer::PAYMENT_PROVIDERS.each do |type|
        value type
      end
    end
  end
end
