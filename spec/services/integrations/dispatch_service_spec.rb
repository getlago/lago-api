# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::DispatchService do
  subject(:result) { described_class.call(event: :invoice_finalized, record: invoice, **options) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }

  let(:options) { {} }
  let(:invoice) { create(:invoice, customer:, organization:, status:, self_billed:) }
  let(:status) { :finalized }
  let(:self_billed) { false }

  let(:xero_integration) { create(:xero_integration, organization:, sync_invoices: true) }
  let(:xero_customer) { create(:xero_customer, integration: xero_integration, customer:, created_at: 2.days.ago) }
  let(:hubspot_integration) { create(:hubspot_integration, organization:, sync_invoices: true) }
  let(:hubspot_customer) { create(:hubspot_customer, integration: hubspot_integration, customer:, created_at: 1.day.ago) }
  let(:netsuite_integration) { create(:netsuite_integration, organization:, sync_invoices: true) }
  let(:netsuite_customer) { create(:netsuite_customer, integration: netsuite_integration, customer:) }

  context "when the customer has no integration" do
    it "enqueues nothing" do
      expect { result }.not_to have_enqueued_job

      expect(result).to be_success
      expect(result.enqueued).to eq([])
    end
  end

  context "when the customer is linked to Xero and Hubspot" do
    before do
      xero_customer
      hubspot_customer
    end

    it "enqueues one job per link" do
      expect { result }
        .to have_enqueued_job(Integrations::HandleEventJob).with("invoice_finalized", invoice, xero_customer)
        .and have_enqueued_job(Integrations::HandleEventJob).with("invoice_finalized", invoice, hubspot_customer)

      expect(result.enqueued).to eq(%w[xero hubspot])
    end

    it "does not enqueue the jobs of the previous structure" do
      expect { result }.not_to have_enqueued_job(Integrations::Aggregator::Invoices::CreateJob)
      expect { described_class.call(event: :invoice_finalized, record: invoice) }
        .not_to have_enqueued_job(Integrations::Aggregator::Invoices::Hubspot::CreateJob)
    end

    context "when only one category is asked for" do
      let(:options) { {categories: [:crm]} }

      it "enqueues the job of that category only" do
        expect { result }.to have_enqueued_job(Integrations::HandleEventJob).exactly(:once)
          .with("invoice_finalized", invoice, hubspot_customer)

        expect(result.enqueued).to eq(%w[hubspot])
      end
    end

    context "when the invoice is not finalized" do
      let(:status) { :draft }

      it "enqueues nothing" do
        expect { result }.not_to have_enqueued_job
      end
    end

    context "when the invoice is self billed" do
      let(:self_billed) { true }

      it "enqueues nothing" do
        expect { result }.not_to have_enqueued_job
      end
    end

    context "when an integration does not sync invoices" do
      let(:xero_integration) { create(:xero_integration, organization:, sync_invoices: false) }

      it "skips that integration" do
        expect { result }.to have_enqueued_job(Integrations::HandleEventJob).exactly(:once)

        expect(result.enqueued).to eq(%w[hubspot])
      end
    end

    context "when the invoice bills the product catalog" do
      before { allow(invoice).to receive(:product_catalog?).and_return(true) }

      it "skips the accounting integration" do
        expect { result }.to have_enqueued_job(Integrations::HandleEventJob).exactly(:once)

        expect(result.enqueued).to eq(%w[hubspot])
      end
    end
  end

  context "when the customer is linked to an integration that is not moved yet" do
    before { netsuite_customer }

    it "enqueues the job of the previous structure" do
      expect { result }.to have_enqueued_job(Integrations::Aggregator::Invoices::CreateJob).with(invoice:)

      expect(result.enqueued).to eq(%w[netsuite])
    end

    it "does not enqueue the shared job" do
      expect { result }.not_to have_enqueued_job(Integrations::HandleEventJob)
    end
  end

  context "when the customer is linked to an integration that does not subscribe to the event" do
    before { create(:anrok_customer, customer:, integration: create(:anrok_integration, organization:)) }

    it "enqueues nothing" do
      expect { result }.not_to have_enqueued_job

      expect(result.enqueued).to eq([])
    end
  end

  context "when called inside a transaction" do
    before { xero_customer }

    it "enqueues once the transaction commits" do
      expect { result }.to have_enqueued_job_after_commit(Integrations::HandleEventJob)
    end
  end
end
