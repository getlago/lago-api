# frozen_string_literal: true

module Integrations
  module Aggregator
    module Contacts
      module Payloads
        class Netsuite < BasePayload
          BASE_LIMIT = 30
          ADDRESS_LINE_LIMIT = 150
          CITY_LIMIT = 50
          COMPANY_NAME_LIMIT = 83

          def create_body
            {
              "type" => "customer", # Fixed value
              "isDynamic" => true, # Fixed value
              "columns" => {
                "isperson" => isperson,
                "subsidiary" => subsidiary_id,
                "custentity_lago_id" => customer.id,
                "custentity_lago_sf_id" => customer.external_salesforce_id,
                "custentity_lago_customer_link" => customer_url,
                "email" => email,
                "phone" => phone,
                "entityid" => customer.external_id,
                "autoname" => false # fixed value
              }.merge(names),
              "options" => {
                "ignoreMandatoryFields" => false # Fixed value
              }
            }.merge(include_lines? ? {"lines" => lines} : {})
          end

          def update_body
            {
              "type" => "customer",
              "recordId" => integration_customer.external_customer_id,
              "columns" => {
                "isperson" => isperson,
                "subsidiary" => integration_customer.subsidiary_id,
                "custentity_lago_sf_id" => customer.external_salesforce_id,
                "custentity_lago_customer_link" => customer_url,
                "email" => email,
                "phone" => phone,
                "entityid" => customer.external_id,
                "autoname" => false # fixed value
              }.merge(names),
              "options" => {
                "isDynamic" => false
              }
            }
          end

          private

          def names
            company_name = customer.name&.first(COMPANY_NAME_LIMIT)

            # customer_type might be nil -> in that case it's a company so we better check for an individual type here
            return {"companyname" => company_name} unless customer.customer_type_individual?

            names_hash = {
              "firstname" => customer.firstname&.first(BASE_LIMIT),
              "lastname" => customer.lastname&.first(BASE_LIMIT)
            }

            company_name.present? ? names_hash.merge("companyname" => company_name) : names_hash
          end

          def isperson
            customer.customer_type_individual? ? "T" : "F"
          end

          def include_lines?
            !integration.legacy_script && !customer.empty_billing_and_shipping_address?
          end

          def lines
            line_items = if customer.same_billing_and_shipping_address?
              [address_line_item(billing_address, default_billing: true, default_shipping: true)]
            else
              [
                address_line_item(billing_address, default_billing: true, default_shipping: false),
                address_line_item(customer.shipping_address, default_billing: false, default_shipping: true)
              ]
            end

            [{"lineItems" => line_items, "sublistId" => "addressbook"}]
          end

          def address_line_item(address, default_billing:, default_shipping:)
            {
              "defaultshipping" => default_shipping,
              "defaultbilling" => default_billing,
              "subObjectId" => "addressbookaddress",
              "subObject" => {
                "addr1" => address[:address_line1]&.first(ADDRESS_LINE_LIMIT),
                "addr2" => address[:address_line2]&.first(ADDRESS_LINE_LIMIT),
                "city" => address[:city]&.first(CITY_LIMIT),
                "zip" => address[:zipcode],
                "state" => address[:state]&.first(BASE_LIMIT),
                "country" => address[:country]
              }
            }
          end

          def billing_address
            customer.slice(:address_line1, :address_line2, :city, :zipcode, :state, :country)
          end
        end
      end
    end
  end
end
