# frozen_string_literal: true

module Integrations
  module Aggregator
    module Taxes
      module CreditNotes
        module Payloads
          class Base < Integrations::Aggregator::Taxes::BasePayload
            def initialize(integration:, customer:, integration_customer:, credit_note:)
              super(integration:, billing_entity: customer.billing_entity)

              @customer = customer
              @integration_customer = integration_customer
              @credit_note = credit_note
            end

            private

            attr_reader :customer, :integration_customer, :credit_note

            def ordered_items
              credit_note.items.order(created_at: :asc, id: :asc).preload(:fee)
            end

            # A partial note can inherit a rounding cent from earlier credits. Split its
            # booked subtotal over the lines the provider will actually receive.
            def line_amounts(groups)
              unless credit_note.cumulative_rounding?
                return groups.map { |items| items.sum(&:sub_total_excluding_taxes_amount_cents).round }
              end

              weights = groups.map do |items|
                items.sum { |item| item.credited_portion(item.fee.sub_total_excluding_taxes_amount_cents) }
              end
              Allocation.call(credit_note.sub_total_excluding_taxes_amount_cents, weights)
            end
          end
        end
      end
    end
  end
end
