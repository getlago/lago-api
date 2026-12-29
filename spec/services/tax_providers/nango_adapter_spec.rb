# frozen_string_literal: true

require "rails_helper"

RSpec.describe TaxProviders::NangoAdapter do
  subject(:adapter) { described_class.new }

  describe "#draft" do
    let(:invoice) { build_stubbed(:invoice) }
    let(:fees) { [build_stubbed(:fee)] }
    let(:draft_result) { Integrations::Aggregator::Taxes::Invoices::CreateDraftService::Result.new }

    before do
      allow(Integrations::Aggregator::Taxes::Invoices::CreateDraftService).to receive(:call).and_return(draft_result)
    end

    it "calls the draft service with the same arguments and returns its result" do
      expect(adapter.draft(invoice:, fees:, reuse_tax_rates: true)).to be(draft_result)

      expect(Integrations::Aggregator::Taxes::Invoices::CreateDraftService)
        .to have_received(:call).with(invoice:, fees:, reuse_tax_rates: true)
    end

    it "passes only the given arguments, so the draft service keeps its defaults" do
      adapter.draft(invoice:)

      expect(Integrations::Aggregator::Taxes::Invoices::CreateDraftService).to have_received(:call).with(invoice:)
    end

    it "does not forward usage:" do
      adapter.draft(invoice:, fees:, usage: build_stubbed(:subscription))

      expect(Integrations::Aggregator::Taxes::Invoices::CreateDraftService).to have_received(:call).with(invoice:, fees:)
    end

    it "refuses an unknown argument" do
      allow(Integrations::Aggregator::Taxes::Invoices::CreateDraftService).to receive(:call).and_call_original

      expect { adapter.draft(invoice:, unknown: true) }.to raise_error(ArgumentError)
    end

    context "when the draft service raises" do
      before do
        allow(Integrations::Aggregator::Taxes::Invoices::CreateDraftService)
          .to receive(:call).and_raise(Integrations::Aggregator::ServerError, "500: error")
      end

      it "lets the error reach the caller" do
        expect { adapter.draft(invoice:, fees:) }.to raise_error(Integrations::Aggregator::ServerError, "500: error")
      end
    end
  end
end
