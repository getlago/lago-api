# frozen_string_literal: true

require "rails_helper"

RSpec.describe TaxProviders::DraftTaxesCacheService do
  let(:integration) { create(:anrok_integration) }

  it "requires a subclass to name its TTL variable" do
    expect { described_class.new(integration:, payload: {}) }.to raise_error(NotImplementedError)
  end

  context "with a subclass that only names its TTL variable" do
    let(:subclass) do
      Class.new(described_class) do
        private

        def ttl_variable = "LAGO_TEST_DRAFT_TAXES_CACHE_TTL_SECONDS"
      end
    end

    it "requires the provider, the key version and the payload digest" do
      expect { subclass.new(integration:, payload: {}).cache_key }.to raise_error(NotImplementedError)
    end
  end
end
