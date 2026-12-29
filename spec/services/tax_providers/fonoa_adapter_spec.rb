# frozen_string_literal: true

require "rails_helper"

RSpec.describe TaxProviders::FonoaAdapter do
  subject(:adapter) { described_class.new }

  describe "#draft" do
    let(:invoice) { build_stubbed(:invoice) }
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
  end
end
