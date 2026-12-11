# frozen_string_literal: true

module UsageMonitoring
  class ProcessCatalogWalletAlertsJob < ApplicationJob
    queue_as do
      Utils::DedicatedWorkerConfig.queue_for(
        arguments.first&.organization_id,
        dedicated: Utils::DedicatedWorkerConfig::DEDICATED_ALERTS_QUEUE,
        default: ActiveModel::Type::Boolean.new.cast(ENV["SIDEKIQ_ALERTS"]) ? :alerts_high_priority : :default
      )
    end

    # Not until_executed as v1's: no balance refresh re-dispatches a change committed during a run
    unique :until_executing, on_conflict: :log

    def perform(catalog_wallet)
      ProcessCatalogWalletAlertsService.call!(catalog_wallet:) if License.premium?
    end
  end
end
