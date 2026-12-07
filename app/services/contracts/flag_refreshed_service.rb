# frozen_string_literal: true

module Contracts
  class FlagRefreshedService < BaseService
    Result = BaseResult

    def initialize(organization_id:, external_contract_id:)
      @organization_id = organization_id
      @external_contract_id = external_contract_id
      super
    end

    def call
      return result unless organization&.product_catalog_enabled?

      contract = organization.contracts.active.find_by(external_id: external_contract_id)
      return result unless contract

      if organization.catalog_wallets_enabled?
        # As v1, the clock refreshes the flagged contract, so a busy contract refreshes once per interval.
        contract.flag_wallets_for_refresh(only_when_unflagged: true)
      end

      UsageMonitoring::TrackContractActivityService.call!(contract:)

      result
    end

    private

    attr_reader :organization_id, :external_contract_id

    def organization
      @organization ||= Organization.find_by(id: organization_id)
    end
  end
end
