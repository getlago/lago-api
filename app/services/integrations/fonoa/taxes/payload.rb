# frozen_string_literal: true

module Integrations
  module Fonoa
    module Taxes
      # Builds the body of POST /tax/v2/calculations. Refusals raise before any request is made.
      class Payload < Integrations::Aggregator::Taxes::BasePayload
        MAX_LINES = 100
        MAX_CURRENCY_EXPONENT = 2
        DESCRIPTION_LIMIT = 128
        STATE_COUNTRIES = %w[us ca].freeze
        US_ZIP_CODE_DIGITS = [5, 9].freeze

        Line = Data.define(:line_id, :fee, :amount_cents, :tax_category_code)

        delegate :currency, to: :invoice
        delegate :id, to: :integration, prefix: true

        # Public so the response mapper can report which invoice and integration a refused answer belongs to.
        attr_reader :invoice

        def initialize(integration:, integration_customer:, invoice:, fees:, finalized: false)
          super(integration:, billing_entity: invoice.billing_entity)

          @integration_customer = integration_customer
          @invoice = invoice
          @fees = fees
          @finalized = finalized
        end

        def body
          @body ||= build_body
        end

        def lines
          @lines ||= fees.each_with_index.zip(allocated_amounts).map { |(fee, index), amount_cents| build_line(fee, index, amount_cents) }.freeze
        end

        private

        attr_reader :integration_customer, :fees, :finalized

        def build_body
          validate!

          {
            supplier: supplier,
            customer: customer_party,
            transaction: {
              id: (invoice.id if finalized),
              # Fonoa rounds taxes to the currency's decimals only when it gets the currency here.
              currency:,
              price_includes_tax: false,
              date:,
              description:,
              items: lines.map { |line| item(line) }
            }.compact
          }
        end

        def validate!
          # Fonoa rounds unit prices to 2 decimals, so the net check would refuse most invoices in KWD, BHD, OMR or TND.
          if Money::Currency.new(currency).exponent > MAX_CURRENCY_EXPONENT
            raise Error.new(code: "currency_not_supported", message: "Fonoa supports currencies with at most 2 decimals")
          end

          if fees.size > MAX_LINES
            raise Error.new(code: "too_many_lines", message: "Fonoa accepts at most #{MAX_LINES} lines per calculation")
          end

          if lines.any? { |line| line.tax_category_code.blank? }
            raise Error.new(code: "tax_category_code_missing", message: "A fee has no Fonoa tax category code")
          end

          validate_customer_address!
        end

        # Fonoa refuses these addresses too, but its message does not always name the field.
        def validate_customer_address!
          if shipping_country.blank?
            raise Error.new(code: "validation", message: "customer.country: Missing parameter")
          end

          return unless shipping_country == "us"

          if shipping[:zipcode].blank?
            raise Error.new(code: "validation", message: "customer.zip_code: Missing parameter")
          end

          # Fonoa reads only the digits: it accepts "94105 1234".
          unless US_ZIP_CODE_DIGITS.include?(shipping[:zipcode].scan(/\d/).size)
            raise Error.new(code: "validation", message: "customer.zip_code: Must have 5 or 9 digits")
          end
        end

        def supplier
          country = billing_entity.country.to_s.downcase

          {
            id: billing_entity.code,
            taxable: true,
            country: country.presence,
            tax_region: (billing_entity.state.presence if STATE_COUNTRIES.include?(country)),
            zip_code: (billing_entity.zipcode.presence if country == "us")
          }.compact
        end

        def customer_party
          {
            taxable: integration_customer.fonoa_taxable?,
            country: shipping_country.presence,
            tax_region: (shipping[:state].presence if STATE_COUNTRIES.include?(shipping_country)),
            zip_code: (shipping[:zipcode].presence if shipping_country == "us")
          }.compact
        end

        def shipping
          @shipping ||= invoice.customer.effective_shipping_address
        end

        def shipping_country
          shipping[:country].to_s.downcase
        end

        def date
          invoice.issuing_date
            .in_time_zone(invoice.customer.applicable_timezone)
            .strftime(Integrations::Fonoa::Client::TIMESTAMP_FORMAT)
        end

        def description
          if !invoice.try(:persisted?)
            # A usage invoice, a preview or a form has no stored invoice to point to.
            "lago_draft"
          elsif finalized
            "lago_invoice:#{invoice.id} #{invoice.number}"
          else
            "lago_invoice:#{invoice.id}"
          end
        end

        # Rounding each line on its own can miss the invoice subtotal by a cent per line when a coupon is split
        # over several fees, so the cents lost by flooring go to the lines with the largest remainders.
        def allocated_amounts
          precise = fees.map { |fee| BigDecimal(fee.sub_total_excluding_taxes_amount_cents.to_s) }
          floored = precise.map(&:floor)
          missing = precise.sum.round - floored.sum

          precise.each_with_index
            .sort_by { |amount, index| [-(amount - amount.floor), index] }
            .first(missing)
            .each { |_amount, index| floored[index] += 1 }

          floored
        end

        def build_line(fee, index, amount_cents)
          Line.new(
            line_id: fee.id || (index + 1).to_s,
            fee:,
            amount_cents:,
            tax_category_code: mapped_item(fee)&.external_id
          )
        end

        def item(line)
          {
            id: line.line_id,
            unit_price: Integrations::Fonoa::Client.unit_price(line.amount_cents, currency),
            quantity: 1,
            tax_category_code: line.tax_category_code,
            description: line.fee.invoice_name.to_s.first(DESCRIPTION_LIMIT).presence
          }.compact
        end
      end
    end
  end
end
