# frozen_string_literal: true

require "rails_helper"

RSpec.describe TaxProviders::FonoaAdapter do
  subject(:adapter) { described_class.new }

  describe "#draft" do
    let(:invoice) { build_stubbed(:invoice) }

    it "raises NotImplementedError" do
      expect { adapter.draft(invoice:, fees: [build_stubbed(:fee)], reuse_tax_rates: true) }
        .to raise_error(NotImplementedError)
    end

    it "raises NotImplementedError with an empty fee list" do
      expect { adapter.draft(invoice:, fees: []) }.to raise_error(NotImplementedError)
    end
  end
end
