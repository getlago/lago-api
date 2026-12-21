# frozen_string_literal: true

require "rails_helper"

RSpec.describe UsageMonitoring::TrackLifetimeAlertActivitiesService, :premium do
  subject(:result) { described_class.call(organization:, contracts: Contract.where(id: changed_contract.id)) }

  let(:organization) { create(:organization, feature_flags: %w[product_catalog]) }
  let(:customer) { create(:customer, organization:) }
  let(:contract) { create(:contract, organization:, customer:) }
  let(:changed_contract) { contract }
  let(:alert) { create(:contract_usage_amount_alert, :lifetime, organization:, contract_external_id: contract.external_id) }

  before { alert }

  def tracked_contract_ids
    UsageMonitoring::ContractActivity.where(organization:).pluck(:contract_id)
  end

  it "tracks the contract once the transaction commits" do
    ApplicationRecord.transaction do
      expect(result).to be_success
      expect(tracked_contract_ids).to be_empty
    end

    expect(tracked_contract_ids).to eq([contract.id])
  end

  context "when the fees of a contract it replaced changed" do
    let(:changed_contract) do
      create(:contract, :terminated, organization:, customer:, external_id: contract.external_id, started_at: 2.months.ago)
    end

    it "tracks the contract that now holds the external id" do
      result

      expect(tracked_contract_ids).to eq([contract.id])
    end
  end

  context "when the alert watches the contract interval" do
    let(:alert) { create(:contract_usage_amount_alert, organization:, contract_external_id: contract.external_id) }

    it "tracks nothing" do
      result

      expect(tracked_contract_ids).to be_empty
    end
  end

  context "with a lifetime alert of another organization on the same external id" do
    let(:alert) do
      create(:contract_usage_amount_alert, :lifetime, organization: create(:organization), contract_external_id: contract.external_id)
    end

    it "tracks nothing" do
      result

      expect(tracked_contract_ids).to be_empty
    end
  end
end
