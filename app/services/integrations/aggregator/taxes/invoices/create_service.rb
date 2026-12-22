# frozen_string_literal: true

module Integrations
  module Aggregator
    module Taxes
      module Invoices
        class CreateService < BaseService
          THROTTLED_PROVIDERS = %i[anrok avalara].freeze

          # A wallet can still cover the whole invoice. Only an actual request consumes quota.
          def rate_limit_error
            name = provider&.to_sym if integration
            return unless THROTTLED_PROVIDERS.include?(name)

            throttling_error(name) unless Throttling.for(name).check(:client, throttle_key, false)
          end

          def action_name
            case provider
            when "anrok"
              "anrok-create-or-update-transaction"
            when "avalara"
              "request-tax-finalized-invoice"
            end
          end

          def call
            return result unless integration
            # A credit purchase is not committed to Fonoa: its taxes are calculated again when it settles.
            return fonoa_taxes(finalized: !invoice.credit_purchase?) if fonoa?
            return result unless ::Integrations::BaseIntegration::INTEGRATION_TAX_TYPES.include?(integration.type)
            return no_taxable_fees_result if taxable_fees.empty?

            throttle!(*THROTTLED_PROVIDERS)

            response = trigger_action(payload)
            body = parse_response(response)

            process_response(body)
            assign_external_customer_id
            create_integration_resource if integration.type.to_s == "Integrations::AvalaraIntegration" && result.succeeded_id

            result
          rescue LagoHttpClient::HttpError => e
            raise Integrations::Aggregator::RequestLimitError.new(e) if request_limit_error?(e)
            raise Integrations::Aggregator::BadGatewayError.new(e.error_body, e.uri) if bad_gateway_error?(e)
            raise Integrations::Aggregator::TaskInProgressError if task_in_progress_error?(e)
            raise Integrations::Aggregator::TaskExpiredError if task_expired_error?(e)
            raise Integrations::Aggregator::OrchestratorFailureError if orchestrator_failure_error?(e)

            code = code(e)
            message = message(e)

            result.service_failure!(code:, message:)
          rescue Net::ReadTimeout, Net::OpenTimeout, OpenSSL::SSL::SSLError => e
            raise Integrations::Aggregator::TimeoutError, e.message
          end

          private

          # A refused purchase hears of it from Invoices::CloseCreditPurchaseService, once its close commits.
          def notify_tax_error?
            super && !(fonoa? && invoice.credit_purchase?)
          end

          def payload
            payload_body = Integrations::Aggregator::Taxes::Invoices::Payloads::Factory.new_instance(
              integration:,
              invoice:,
              customer:,
              integration_customer:,
              fees: payload_fees
            ).body

            invoice_data = payload_body.first
            invoice_data["id"] = invoice.id
            if integration.type.to_s == "Integrations::AvalaraIntegration"
              invoice_data["type"] = invoice.voided? ? "returnInvoice" : "salesInvoice"
            end

            [invoice_data]
          end

          def create_integration_resource
            attributes = {
              organization_id: integration.organization_id,
              syncable_id: invoice.id,
              syncable_type: "Invoice",
              integration_id: integration.id,
              resource_type: :invoice
            }
            if invoice.contract? && invoice.pending?
              IntegrationResource.find_or_initialize_by(attributes).update!(external_id: result.succeeded_id)
            else
              IntegrationResource.create!(**attributes, external_id: result.succeeded_id)
            end
          end
        end
      end
    end
  end
end
