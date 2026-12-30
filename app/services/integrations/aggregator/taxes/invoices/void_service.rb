# frozen_string_literal: true

module Integrations
  module Aggregator
    module Taxes
      module Invoices
        class VoidService < BaseService
          def action_name
            case provider
            when "anrok"
              "anrok-void-transaction"
            when "avalara"
              "void-invoice"
            end
          end

          def call
            return result unless integration
            return result unless ::Integrations::BaseIntegration::INTEGRATION_TAX_TYPES.include?(integration.type)
            return result if never_reported?

            response = trigger_action(payload)
            body = JSON.parse(response.body)

            process_void_response(body)

            result
          rescue LagoHttpClient::HttpError => e
            raise RequestLimitError.new(e) if request_limit_error?(e)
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

          # Zero-amount fees are still reported unless before-tax credit covered the invoice.
          # A recorded transaction always needs a void, even if the fees have since changed.
          def never_reported?
            fully_covered = invoice.prepaid_credit_before_tax_amount_cents.positive? && fees.none?(&:taxable?)
            (fees.empty? || fully_covered) && reported_resources.none?
          end

          def reported_resources
            invoice.integration_resources.where(integration:, resource_type: :invoice)
          end

          def payload
            case integration.type.to_s
            when "Integrations::AvalaraIntegration"
              [
                {
                  "company_code" => integration.company_code,
                  "id" => invoice.id
                }
              ]
            else
              [
                {
                  "id" => invoice.id
                }
              ]
            end
          end
        end
      end
    end
  end
end
