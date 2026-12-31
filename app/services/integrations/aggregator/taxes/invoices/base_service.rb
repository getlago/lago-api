# frozen_string_literal: true

module Integrations
  module Aggregator
    module Taxes
      module Invoices
        class BaseService < Integrations::Aggregator::Taxes::BaseService
          include Integrations::Aggregator::Taxes::TaxableFees

          def initialize(invoice:, fees: nil)
            @invoice = invoice
            @fees = fees || invoice.fees

            super()
          end

          private

          attr_reader :invoice, :fees

          delegate :customer, to: :invoice, allow_nil: true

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
