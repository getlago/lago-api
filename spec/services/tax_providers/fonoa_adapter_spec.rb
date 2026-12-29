# frozen_string_literal: true

require "rails_helper"

RSpec.describe TaxProviders::FonoaAdapter do
  subject(:adapter) { described_class.new }

  describe "#draft" do
    let(:customer) { build_stubbed(:customer, timezone: "Asia/Tokyo") }
    let(:invoice) { build_stubbed(:invoice, customer:) }
    let(:fees) { [build_stubbed(:fee)] }
    let(:calculate_result) { Integrations::Fonoa::Taxes::CalculateService::Result.new }

    before do
      allow(Integrations::Fonoa::Taxes::CalculateService).to receive(:call).and_return(calculate_result)
    end

    it "calculates the taxes of the given fees and returns the result" do
      expect(adapter.draft(invoice:, fees:, reuse_tax_rates: true)).to be(calculate_result)

      expect(Integrations::Fonoa::Taxes::CalculateService).to have_received(:call).with(invoice:, fees:)
    end

    it "takes the invoice fees when no fee is given" do
      allow(invoice).to receive(:fees).and_return(fees)

      adapter.draft(invoice:)

      expect(Integrations::Fonoa::Taxes::CalculateService).to have_received(:call).with(invoice:, fees:)
    end

    context "with the usage of a subscription" do
      let(:subscription) { build_stubbed(:subscription, external_id: "sub_1") }

      it "taxes it today in the customer timezone" do
        # 23:30 UTC on Dec 31 is already Jan 1 in Tokyo (UTC+9).
        travel_to(Time.utc(2026, 12, 31, 23, 30)) do
          adapter.draft(invoice:, fees:, usage: subscription)
        end

        expect(Integrations::Fonoa::Taxes::CalculateService).to have_received(:call)
          .with(invoice:, fees:, issuing_date: Date.new(2027, 1, 1), description: "lago_usage:sub_1")
      end
    end

    context "with the usage of a contract" do
      let(:contract) { build_stubbed(:contract, external_id: "contract_1") }

      it "names the contract in the description and keeps the invoice date" do
        adapter.draft(invoice:, fees:, usage: contract)

        expect(Integrations::Fonoa::Taxes::CalculateService).to have_received(:call)
          .with(invoice:, fees:, description: "lago_contract_usage:contract_1")
      end
    end
  end
end
