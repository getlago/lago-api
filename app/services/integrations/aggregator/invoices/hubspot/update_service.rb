# frozen_string_literal: true

module Integrations
  module Aggregator
    module Invoices
      module Hubspot
        class UpdateService < BaseService
          Result = BaseResult[:invoice_id, :external_id]

          def action_name
            "update-record"
          end

          def call
            return result unless integration
            return result unless integration.sync_invoices
            return result unless payload.integration_invoice

            Integrations::Hubspot::Invoices::DeployPropertiesService.call(integration:)

            throttle!(:hubspot)

            response = trigger_action(payload.update_body)
            body = JSON.parse(response.body)

            result.external_id = body["id"]
            result
          rescue LagoHttpClient::HttpError => e
            raise RequestLimitError.new(e) if request_limit_error?(e)

            code = code(e)
            message = message(e)

            deliver_error_webhook(customer:, code:, message:)

            result
          end

          def call_async
            return result.not_found_failure!(resource: "invoice") unless invoice

            ::Integrations::Aggregator::Invoices::Hubspot::UpdateJob.perform_after_commit(invoice:)

            result.invoice_id = invoice.id
            result
          end
        end
      end
    end
  end
end
