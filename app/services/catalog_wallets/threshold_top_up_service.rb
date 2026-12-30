# frozen_string_literal: true

module CatalogWallets
  class ThresholdTopUpService < BaseService
    Result = BaseResult

    def initialize(wallet:)
      @wallet = wallet
      super
    end

    def call
      return result if wallet.organization.billing_paused?

      eligibility = ThresholdTopUp::Eligibility.new(wallet:)

      if eligibility.live? && eligibility.due?
        CatalogWallets::ThresholdTopUp::CreateJob.perform_after_commit(wallet.id)
      end

      result
    end

    private

    attr_reader :wallet
  end
end
