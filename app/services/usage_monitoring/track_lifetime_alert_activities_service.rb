# frozen_string_literal: true

module UsageMonitoring
  # A lifetime value reads the fees of every contract of its external id, so a change to the fees of any of them, a
  # replaced contract included, is evaluated on the contract that holds the external id now.
  class TrackLifetimeAlertActivitiesService < BaseService
    Result = BaseResult

    def initialize(organization:, contracts:)
      @organization = organization
      @contracts = contracts
      super
    end

    def call
      # After commit, so the evaluation reads the fees of the transaction that changed them
      after_commit do
        lifetime_external_ids = ContractAlert
          .where(organization_id: organization.id, window_type: :lifetime, contract_external_id: contracts.select(:external_id))
          .select(:contract_external_id)

        organization.contracts.active.where(external_id: lifetime_external_ids).find_each do |contract|
          TrackContractActivityService.call!(contract:)
        end
      end

      result
    end

    private

    attr_reader :organization, :contracts
  end
end
