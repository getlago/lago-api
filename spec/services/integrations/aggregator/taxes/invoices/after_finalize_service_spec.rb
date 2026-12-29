# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Aggregator::Taxes::Invoices::AfterFinalizeService do
  subject(:result) { described_class.call(invoice:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:invoice) { create(:invoice, organization:, customer:, status:) }
  let(:status) { :finalized }
  let(:integration) { create(:fonoa_integration, organization:) }

  before { create(:fonoa_customer, integration:, customer:) }

  context "when a Fonoa calculation is stored for the finalized invoice" do
    before { create(:integration_resource, organization:, integration:, syncable: invoice, resource_type: :invoice) }

    it "enqueues the commit after the transaction" do
      expect { result }.to have_enqueued_job_after_commit(Integrations::Fonoa::Taxes::CommitJob).with(invoice)
      expect(result).to be_success
    end

    context "when the invoice is not finalized" do
      let(:status) { :draft }

      it "enqueues nothing" do
        expect { result }.not_to have_enqueued_job(Integrations::Fonoa::Taxes::CommitJob)
      end
    end
  end

  context "when the calculation is stored for another integration" do
    before do
      create(:integration_resource, organization:, integration: create(:anrok_integration, organization:), syncable: invoice, resource_type: :invoice)
    end

    it "enqueues nothing" do
      expect { result }.not_to have_enqueued_job(Integrations::Fonoa::Taxes::CommitJob)
    end
  end

  context "when no calculation is stored" do
    it "enqueues nothing" do
      expect { result }.not_to have_enqueued_job(Integrations::Fonoa::Taxes::CommitJob)
    end
  end

  context "when the customer is taxed by Anrok" do
    before do
      customer.integration_customers.destroy_all
      create(:anrok_customer, integration: create(:anrok_integration, organization:), customer:)
      create(:integration_resource, organization:, integration:, syncable: invoice, resource_type: :invoice)
    end

    it "enqueues nothing" do
      expect { result }.not_to have_enqueued_job(Integrations::Fonoa::Taxes::CommitJob)
    end
  end
end
