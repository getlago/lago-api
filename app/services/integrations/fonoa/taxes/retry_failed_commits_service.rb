# frozen_string_literal: true

module Integrations
  module Fonoa
    module Taxes
      # Sends again the commits Fonoa refused, once the integration settings that made them fail are fixed.
      class RetryFailedCommitsService < BaseService
        Result = BaseResult

        def initialize(integration:)
          @integration = integration

          super
        end

        def call
          invoices.find_each { CommitJob.perform_after_commit(it) }

          result
        end

        private

        attr_reader :integration

        def invoices
          calculations = IntegrationResource.where(
            organization_id: integration.organization_id,
            integration:,
            resource_type: :invoice,
            syncable_type: "Invoice"
          )
          failures = ErrorDetail.tax_error
            .where(organization_id: integration.organization_id, owner_type: "Invoice")
            .where("details ->> 'tax_error' = ?", CommitService::COMMIT_FAILED)

          Invoice.finalized
            .where(organization_id: integration.organization_id)
            .where(id: calculations.select(:syncable_id))
            .where(id: failures.select(:owner_id))
        end
      end
    end
  end
end
