# frozen_string_literal: true

module Organizations
  # Purges ClickHouse again once organizations are deleted, for the rows that landed there during their purge.
  class PurgeClickhouseJob < ApplicationJob
    queue_as :long_running

    retry_on Organizations::PurgeClickhouseService::TemporaryError, wait: :polynomially_longer, attempts: 6

    def perform(organization_ids)
      result = Organizations::PurgeClickhouseService.call!(
        organization_ids:,
        time_budget: OrganizationDeletionRequests::PurgeService::TIME_BUDGET
      )
      if result.deleted_counts.any?
        Rails.logger.info("Organizations #{organization_ids.join(", ")}: ClickHouse sweep #{result.deleted_counts.to_json}")
      end

      self.class.perform_later(organization_ids) unless result.finished
    end
  end
end
