# frozen_string_literal: true

module Integrations
  module Fonoa
    module Taxes
      class CommitService < BaseService
        Result = BaseResult

        # Fonoa spells the status this way.
        COMMITTED_STATUS = "commited"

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
          return result.fail_with_error!(current.error) unless current.success?
          return if committed?(current)

          committed = client.commit(calculation_id, timestamp: Time.current.utc)
          return result.fail_with_error!(committed.error) unless committed.success?

          current = client.get_calculation(calculation_id)
          return result.fail_with_error!(current.error) unless current.success?

          raise CommitPendingError, "Fonoa still answers calculated for the invoice calculation" unless committed?(current)
        end

        def committed?(client_result)
          client_result.calculation.dig("data", "status") == COMMITTED_STATUS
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
