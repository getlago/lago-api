# frozen_string_literal: true

module Integrations
  module Fonoa
    module Taxes
      class CommitService < BaseService
        Result = BaseResult

        # Fonoa spells the status this way.
        COMMITTED_STATUS = "commited"
        COMMIT_FAILED = "commit_failed"

        def initialize(invoice:)
          @invoice = invoice

          super
        end

        def call
          return result unless invoice.finalized?
          return result if calculation_id.blank?

          InvoiceLockService.call(invoice:) { commit }

          result
        end

        private

        attr_reader :invoice

        def commit
          # The invoice may have been voided while the job waited for the lock.
          return unless invoice.reload.finalized?

          current = client.get_calculation(calculation_id)
          return record_failure(current) unless current.success?
          return clear_failure if committed?(current)

          committed = client.commit(calculation_id, timestamp: Time.current.utc)
          return record_failure(committed) unless committed.success?

          current = client.get_calculation(calculation_id)
          return record_failure(current) unless current.success?

          if committed?(current)
            clear_failure
          else
            raise CommitPendingError, "Fonoa still answers calculated for the invoice calculation"
          end
        end

        def committed?(client_result)
          client_result.calculation.dig("data", "status") == COMMITTED_STATUS
        end

        def clear_failure
          invoice.error_details.tax_error
            .where("details ->> 'tax_error' = ?", COMMIT_FAILED)
            .update_all(deleted_at: Time.current, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
        end

        def record_failure(client_result)
          RecordCommitFailureService.call!(
            invoice:,
            message: client_result.error.error_message,
            error_code: client_result.error.try(:error_code)
          )
        end

        def integration_resource
          # Accounting integrations store their invoice ids with the same resource type.
          @integration_resource ||= IntegrationResource
            .joins(:integration)
            .where(
              organization_id: invoice.organization_id,
              syncable: invoice,
              resource_type: :invoice,
              integrations: {type: "Integrations::FonoaIntegration"}
            )
            .order(:created_at)
            .first
        end

        def calculation_id
          integration_resource&.external_id
        end

        def client
          @client ||= Client.new(integration: integration_resource.integration)
        end
      end
    end
  end
end
