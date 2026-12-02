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

      catalog_wallet.alerts.order(:id).each do |alert|
        evaluate(alert)
      rescue => e
        exception_to_raise ||= e
      end

      raise exception_to_raise if exception_to_raise
    end

    def evaluate(alert)
      if alert.previous_value.nil?
        # The alerts were read before the wallet was reloaded under another alert's lock: one baselined since is not missing
        report_missing_baseline(alert) if alert.baseline_due?(catalog_wallet) && alert.reload.previous_value.nil?
      else
        ProcessAlertService.call!(alert:, alertable: catalog_wallet, current_metrics: catalog_wallet)
      end
    rescue ActiveRecord::RecordNotFound => e
      # Deleted since it was loaded: its lock no longer finds it
      raise unless e.model == alert.class.name
    end

    # Taken now, the baseline would swallow the crossing that brought the wallet here, so it is reported, not taken
    def report_missing_baseline(alert)
      message = "[alerts] catalog wallet alert without a baseline"
      context = {alert_id: alert.id, catalog_wallet_id: catalog_wallet.id, organization_id: catalog_wallet.organization_id}

      Rails.logger.warn("#{message} #{context.map { |k, v| "#{k}=#{v}" }.join(" ")}")
      Sentry.capture_message(message, level: :warning, extra: context)
    end
  end
end
