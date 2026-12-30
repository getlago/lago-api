# frozen_string_literal: true

module Integrations
  module Aggregator
    module Subscriptions
      module Hubspot
        class BaseService < Integrations::Aggregator::Subscriptions::BaseService
          private

          def integration_customer
            @integration_customer ||= subscription&.hubspot_integration_customer
          end

          def payload
            Integrations::Aggregator::Subscriptions::Payloads::Factory.new_instance(
              integration_customer:,
              subscription:
            )
          end
        end
      end
    end
  end
end
