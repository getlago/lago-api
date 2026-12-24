# frozen_string_literal: true

module Integrations
  module Fonoa
    module Taxes
      # Turns the parsed answer of POST /tax/v2/calculations into one TaxResult per payload line.
      # Amounts are checked before anything is mapped: a refused answer never reaches the invoice.
      class ResponseMapper
        ROUNDING_MESSAGE = "Fonoa tax amount is not a whole number of the currency's smallest unit"
        # I2 (net total) and I3 (rounding) check the amounts. The other checks guard the shape of the answer.
        COUNTED_INVARIANTS = %w[I2 I3].freeze

        def initialize(payload:, calculation:)
          @payload = payload
          @calculation = calculation
        end

        def call
          check_net_total!
          check_item_amounts!

          results = payload.lines.map { |line| build_result(line) }
          check_tax_total!(results)
          results
        end

        private

        attr_reader :payload, :calculation

        def result
          @result ||= calculation.dig("data", "result") || {}
        end

        def items_by_id
          @items_by_id ||= Array(result["items"]).index_by { |item| item["id"].to_s }
        end

        def subunit
          @subunit ||= Money::Currency.new(payload.currency).subunit_to_unit
        end

        def check_net_total!
          total_net = decimal(result["total_net"])
          sent_cents = payload.lines.sum(&:amount_cents)

          return if total_net && (total_net * subunit).round == sent_cents

          refuse!("I2", "Fonoa net total does not match the lines sent")
        end

        def check_item_amounts!
          items_by_id.each_value do |item|
            tax = decimal(item["indirect_tax_amount"]) || BigDecimal(0)
            breakdown_amounts = breakdown_of(item).map { |entry| decimal(entry["amount"]) || BigDecimal(0) }

            valid = ([tax] + breakdown_amounts).all? { |amount| whole_cents?(amount) } &&
              tax == breakdown_amounts.sum(BigDecimal(0))

            refuse!("I3", ROUNDING_MESSAGE) unless valid

            # Applying provider taxes keys each tax on its name and rate, and fails on a missing one.
            if breakdown_of(item).any? { |entry| entry["rate"].nil? || (entry["name"].blank? && entry["tax_type"].blank?) }
              refuse!("I4", "Fonoa tax breakdown entries must have a rate and a name")
            end
          end
        end

        # The invoice tax is the sum of the line taxes. Fonoa rounds its total once and each line on its own,
        # so the two can differ by up to one smallest currency unit per line, and no more.
        def check_tax_total!(results)
          total_taxes = result["total_taxes"]
          total_cents = (total_taxes.sum { |tax| decimal(tax["amount"]) || BigDecimal(0) } * subunit).round if total_taxes.is_a?(Array)

          return if total_cents && (total_cents - results.sum(&:tax_amount_cents)).abs <= results.size

          refuse!("I5", "Fonoa tax total does not match the line taxes")
        end

        def breakdown_of(item)
          Array(item["tax_breakdown"])
        end

        # The payload refuses currencies with more than 2 decimals, so this also bounds amounts to 2 decimals.
        def whole_cents?(amount)
          cents = amount * subunit
          cents == cents.round
        end

        def refuse!(check, message)
          if COUNTED_INVARIANTS.include?(check)
            Yabeda.tax_providers.invariant_mismatch_total.increment({provider: Client::PROVIDER_NAME, invariant: check})
          end

          Sentry.capture_message(
            "Fonoa calculation refused",
            level: :warning,
            extra: {check:, invoice_id: payload.invoice.id, integration_id: payload.integration_id}
          )

          raise Error.new(code: "amount_mismatch", message:)
        end

        def build_result(line)
          item = items_by_id[line.line_id]
          if item.nil?
            raise Error.new(code: "fee_missing_from_tax_response", message: "Fonoa did not return line #{line.line_id}")
          end

          fee = line.fee

          Integrations::Aggregator::Taxes::TaxResult.new(
            item_key: fee.item_key,
            item_id: fee.id || fee.item_id,
            item_code: line.tax_category_code,
            amount_cents: line.amount_cents,
            tax_amount_cents: cents(item["indirect_tax_amount"]),
            tax_breakdown: breakdown_of(item).map { |entry| build_breakdown_item(entry) }
          )
        end

        def build_breakdown_item(entry)
          amount_cents = cents(entry["amount"])

          Integrations::Aggregator::Taxes::TaxResult::TaxBreakdownItem.new(
            name: entry["name"].presence || entry["tax_type"],
            rate: decimal(entry["rate"])&.to_s("F"),
            tax_amount: amount_cents,
            type: entry["type"],
            allocated_amount_cents: amount_cents
          )
        end

        def cents(value)
          ((decimal(value) || BigDecimal(0)) * subunit).to_i
        end

        # A missing value is nil. Any other value that is not a finite number refuses the whole answer.
        def decimal(value)
          return if value.nil?

          number = BigDecimal(value.to_s)
          return number if number.finite?

          refuse_not_a_number!
        rescue ArgumentError, TypeError
          refuse_not_a_number!
        end

        def refuse_not_a_number!
          refuse!("I6", "Fonoa answer has an amount that is not a number")
        end
      end
    end
  end
end
