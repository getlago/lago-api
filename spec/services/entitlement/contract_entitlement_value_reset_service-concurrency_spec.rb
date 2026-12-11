# frozen_string_literal: true

require "rails_helper"

RSpec.describe Entitlement::ContractEntitlementValueResetService, transaction: false do
  # The organization factory also creates a webhook endpoint.
  let(:organization) { create(:organization, feature_flags: %w[entitlement_events]) }
  let(:customer) { create(:customer, organization:) }
  let(:catalog_plan) { create(:catalog_plan, organization:) }
  let(:contract) { create(:contract, organization:, customer:, catalog_plan:) }
  let(:feature) { create(:feature, organization:, code: "seats") }
  let(:privilege) { create(:privilege, organization:, feature:, code: "max_admins", value_type: "integer") }
  let(:plan_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature:) }
  let(:contract_entitlement) { create(:entitlement, :contract, organization:, contract:, feature:) }
  let(:locked) { Queue.new }
  let(:release) { Queue.new }

  # Committed before the threads start, which only read them.
  before do
    create(:entitlement_value, organization:, entitlement: plan_entitlement, privilege:, value: "3")
    create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege:, value: "5")
  end

  # Frees a lock holder left waiting by a failed expectation.
  after { release << true }

  def sent_webhooks
    ActiveJob::Base.queue_adapter.enqueued_jobs
      .select { it[:job] == SendWebhookJob }
      .map { ActiveJob::Arguments.deserialize(it[:args]) }
  end

  def reset(contract_id)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        described_class.call(contract: Contract.find(contract_id), feature_code: feature.code, privilege_code: privilege.code)
      end
    end
  end

  describe "#call" do
    it "resets the value once, fails the other with an entitlement_value not found and sends one event" do
      holder = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ActiveRecord::Base.transaction do
            Contract.lock("FOR NO KEY UPDATE").find(contract.id)
            locked << true
            release.pop
          end
        end
      end
      locked.pop

      resetters = Array.new(2) { reset(contract.id) }
      # Both resets wait on the lock, so each one reads the contract values once it holds the lock.
      expect(resetters.map { it.join(0.5) }).to eq([nil, nil])

      release << true
      holder.join
      results = resetters.map(&:value)

      expect(results.count(&:success?)).to eq(1)
      expect(results.reject(&:success?).map { it.error.resource }).to eq(["entitlement_value"])
      expect(Entitlement::EntitlementValue.joins(:entitlement).where(entitlement: {contract_id: contract.id})).to be_empty
      expect(sent_webhooks.map(&:first)).to eq(["contract_entitlement.updated"])
      expect(Utils::ActivityLog).to have_received(:produce).with(contract, "contract_entitlement.updated", any_args).once
    end
  end
end
