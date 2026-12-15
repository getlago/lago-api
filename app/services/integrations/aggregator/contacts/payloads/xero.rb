# frozen_string_literal: true

module Integrations
  module Aggregator
    module Contacts
      module Payloads
        class Xero < BasePayload
          def create_body
            super.map { |contact| contact.merge(address_lines) }
          end

          def update_body
            super.map { |contact| contact.merge(address_lines) }
          end

          private

          # The Xero contact actions put the street lines on the same address as the city, zip, state and country.
          def address_lines
            {
              "address_line_1" => customer.address_line1,
              "address_line_2" => customer.address_line2
            }
          end
        end
      end
    end
  end
end
