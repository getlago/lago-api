# frozen_string_literal: true

module Integrations
  module Fonoa
    module Taxes
      # Turns the parsed answer of POST /tax/v2/calculations into one TaxResult per payload line.
      # Amounts are checked before anything is mapped: a refused answer never reaches the invoice.
      class ResponseMapper
        ROUNDING_MESSAGE = "Fonoa rounding must be breakdown-level with 2 decimals"
        MAX_DECIMALS = 2

        def initialize(payload:, calculation:)
          @payload = payload
          @calculation = calculation
        end

        def call
          check_net_total!
          check_item_amounts!

          payload.lines.map { |line| build_result(line) }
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

        # The tax is read per line and per breakdown, never from the response total.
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

            valid = ([tax] + breakdown_amounts).all? { |amount| two_decimals?(amount) && whole_cents?(amount) } &&
              tax == breakdown_amounts.sum(BigDecimal(0))

            refuse!("I3", ROUNDING_MESSAGE) unless valid

            # Applying provider taxes keys each tax on its name and rate, and fails on a missing one.
            if breakdown_of(item).any? { |entry| entry["rate"].nil? || (entry["name"].blank? && entry["tax_type"].blank?) }
              refuse!("I4", "Fonoa tax breakdown entries must have a rate and a name")
            end
          end
        end

        def breakdown_of(item)
          Array(item["tax_breakdown"])
        end

        def two_decimals?(amount)
          amount.round(MAX_DECIMALS) == amount
        end

        # Kept apart so the rule for currencies such as JPY can change without touching the rest.
        def whole_cents?(amount)
          cents = amount * subunit
          cents == cents.round
        end

        def refuse!(check, message)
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

        def decimal(value)
          BigDecimal(value.to_s) unless value.nil?
        end
      end
    end
  end
end
