# frozen_string_literal: true

module Integrations
  module Aggregator
    module Taxes
      module Invoices
        class BaseService < Integrations::Aggregator::Taxes::BaseService
          # allow_fonoa: the caller handles a Fonoa calculation. Fonoa is not called through the aggregator,
          # and the other callers do not support it yet.
          def initialize(invoice:, fees: nil, allow_fonoa: false)
            @invoice = invoice
            @fees = fees || invoice.fees
            @allow_fonoa = allow_fonoa

            super()
          end

          private

          attr_reader :invoice, :fees, :allow_fonoa

          delegate :customer, to: :invoice, allow_nil: true

          # NOTE: A fee with no taxable base incurs no tax, so it is left out of the request to
          #       keep the payload under the provider line-item limit (Anrok and Avalara reject
          #       payloads above 1200 items). Excluded fees are absent from the response and keep
          #       their zero taxes. The invoice itself is still reported even when nothing on it
          #       is taxable, so one fee stands in for it rather than sending an empty array,
          #       which both providers reject.
          def taxable_fees
            @taxable_fees ||= ordered_fees.select(&:taxable?).presence || Array(ordered_fees.first)
          end

          # Persisted fees keep the same order across reporting attempts, including ties
          # in created_at. Unsaved preview and usage fees retain their generation order.
          def ordered_fees
            @ordered_fees ||= fees.sort_by.with_index do |fee, index|
              [fee.created_at || Time.at(0).utc, fee.id.to_s, index]
            end
          end

          # NOTE: A charge split by charge filters or by grouped_by yields one fee per
          #       combination, so a single charge could take dozens of the 1200 line items both
          #       providers accept. Taxation is identical across the split, and equally across
          #       the subscriptions and periods one charge may be billed for on one invoice, so
          #       those collapse into the same line. Only for Anrok, which rounds tax once per
          #       transaction: Avalara rounds per line, so merging lines would change its total.
          def payload_fees
            @payload_fees ||= if integration.type.to_s == "Integrations::AnrokIntegration"
              ChargeFeeGroup.build(taxable_fees)
            else
              taxable_fees
            end
          end

          def fee_groups
            @fee_groups ||= payload_fees.grep(ChargeFeeGroup).index_by(&:item_key)
          end

          def process_response(body)
            super

            result.fees = split_group_taxes(result.fees) if result.success?
          end

          def split_group_taxes(fee_taxes)
            fee_taxes.flat_map do |item|
              group = fee_groups[item.item_key] || fee_groups[item.item_id]

              group ? group.split_taxes(item) : item
            end
          end

          def fonoa?
            allow_fonoa && integration.is_a?(Integrations::FonoaIntegration)
          end

          def fonoa_taxes(finalized:)
            taxes_result = Integrations::Fonoa::Taxes::CalculateService.call(invoice:, fees:, finalized:)

            if taxes_result.failure? && notify_tax_error?
              deliver_tax_error_webhook(customer:, code: taxes_result.error.code, message: taxes_result.error.error_message)
            end

            taxes_result
          end

          # NOTE: Only an invoice carrying no fee at all reaches this, and it has nothing to
          #       report.
          def no_taxable_fees_result
            result.fees = []
            result
          end

          def process_void_response(body)
            invoice_id = body["succeededInvoices"]&.first.try(:[], "id")

            if invoice_id
              result.invoice_id = invoice_id
            else
              code, message = retrieve_error_details(body["failedInvoices"].first["validation_errors"])

              raise Integrations::Aggregator::OutOfMemoryError if message.include?(OUT_OF_MEMORY_ERROR)
              raise Integrations::Aggregator::ServerContentionError, message if server_contention_error?(message)

              deliver_tax_error_webhook(customer:, code:, message:)
              result.service_failure!(code:, message:)
            end
          end
        end
      end
    end
  end
end
