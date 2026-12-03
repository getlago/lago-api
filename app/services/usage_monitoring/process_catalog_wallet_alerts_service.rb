# frozen_string_literal: true

module UsageMonitoring
  class ProcessCatalogWalletAlertsService < BaseService
    Result = BaseResult

    def initialize(catalog_wallet:)
      @catalog_wallet = catalog_wallet
      super
    end

    def call
      catalog_wallet.reload
      evaluate_all if evaluable?

      result
    end

    private

    attr_reader :catalog_wallet

    # Read without a lock: a termination deletes the alerts under its contract lock, and an alert deleted while its
    # evaluation waits is skipped
    def evaluable?
      catalog_wallet.contract.active? && !catalog_wallet.terminated_at?
    end

    # Each alert commits on its own, so one that fails does not keep the others from firing: the first error is raised
    # once they have all been evaluated, as for contract alerts
    def evaluate_all
      exception_to_raise = nil

      begin
        start_waiting_alerts
      rescue => e
        exception_to_raise = e
      end

      catalog_wallet.alerts.order(:id).each do |alert|
        evaluate(alert)
      rescue => e
        exception_to_raise ||= e
      end

      raise exception_to_raise if exception_to_raise
    end

    # As in v1, a balance change only dispatches this run, so the alerts waiting for a funded wallet start here, from the
    # committed balance: a debit committed before the run is taken into the baseline
    def start_waiting_alerts
      CatalogWalletAlerts::BaselineService.call!(catalog_wallet:) if catalog_wallet.alerts.exists?(previous_value: nil)
    end

    # One transaction per alert, so one that raises rolls back only its own evaluation
    def evaluate(alert)
      ActiveRecord::Base.transaction do
        # The wallet before the alert: the history takes this lock anyway, and taken after the alert it deadlocks with a
        # deletion holding the wallet. The reload also gives the evaluation the last committed balance
        catalog_wallet.lock!("FOR KEY SHARE")
        # Read again under the lock, held until the evaluation commits: a termination or a wallet deletion may have
        # deleted the alert since the run loaded it, or a baseline set it
        current = alert.class.lock.find_by(id: alert.id)
        # Still without a baseline, it waits for the credit that funds the wallet and dispatches the next run
        next if current.nil? || current.previous_value.nil?

        ProcessAlertService.call!(alert: current, alertable: catalog_wallet, current_metrics: catalog_wallet)
      end
    end
  end
end
