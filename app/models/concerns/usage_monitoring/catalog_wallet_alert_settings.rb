# frozen_string_literal: true

module UsageMonitoring
  module CatalogWalletAlertSettings
    extend ActiveSupport::Concern

    ALERT_TYPES = {
      balance: "balance",
      ongoing_balance: "ongoing_balance"
    }.freeze

    included do
      include CatalogCodeFormat
      include ThresholdEvaluation

      belongs_to :organization

      enum :alert_type, ALERT_TYPES, validate: true

      validates :code, presence: true
    end

    # ProcessAlertService skips discarded alerts. These alerts are deleted for good, so one that could be loaded
    # is never discarded: ProcessCatalogWalletAlertsService locks each alert again and skips one deleted since.
    def discarded?
      false
    end

    # Both metrics watch a balance going down
    def increasing?
      false
    end

    def decreasing?
      true
    end
  end
end
