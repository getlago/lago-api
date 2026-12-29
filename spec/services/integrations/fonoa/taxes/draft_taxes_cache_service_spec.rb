# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Fonoa::Taxes::DraftTaxesCacheService do
  subject(:cache_service) { described_class.new(integration:, payload:) }

  let(:organization) { create(:organization) }
  let(:integration) { create(:fonoa_integration, organization:, environment: "test") }
  let(:counter) { Yabeda.tax_providers.draft_taxes_cache_total }
  let(:cache) { ActiveSupport::Cache::MemoryStore.new }
  let(:payload) do
    {
      supplier: {id: "entity_fr", taxable: true, country: "fr"},
      customer: {taxable: false, country: "fr"},
      transaction: {
        currency: "EUR",
        price_includes_tax: false,
        date: "2027-01-01T00:00:00+01:00",
        description: "lago_draft",
        items: [{id: "1", unit_price: JSON::Fragment.new("100.0"), quantity: 1, tax_category_code: "fs_0504020000"}]
      }
    }
  end
  let(:calculation) { {"data" => {"result" => {"total_net" => BigDecimal("100"), "items" => []}}} }

  before do
    allow(Rails).to receive(:cache).and_return(cache)
    allow(counter).to receive(:increment)
  end

  describe "#cache_key" do
    it "is scoped to the integration and its settings" do
      expect(cache_service.cache_key).to match(
        %r{\Afonoa-draft-taxes/1/#{integration.id}/#{Regexp.escape(integration.updated_at.utc.iso8601(6))}/\h{64}/\h{64}\z}
      )
    end

    it "changes with the request body" do
      other_payload = payload.deep_merge(transaction: {date: "2027-01-02T00:00:00+01:00"})

      expect(cache_service.cache_key).not_to eq(described_class.new(integration:, payload: other_payload).cache_key)
    end

    it "changes with the environment" do
      key = cache_service.cache_key
      integration.environment = "production"

      expect(described_class.new(integration:, payload:).cache_key).not_to eq(key)
    end

    it "changes with the lookup setting" do
      key = cache_service.cache_key
      integration.lookup_enabled = !integration.lookup_enabled

      expect(described_class.new(integration:, payload:).cache_key).not_to eq(key)
    end
  end

  describe "#call" do
    it "stores a calculation and serves it on the next call" do
      cache_service.call { calculation }
      block_called = false

      served = described_class.new(integration:, payload:).call { block_called = true }

      expect(served).to eq(calculation)
      expect(block_called).to be(false)
      expect(counter).to have_received(:increment).with({provider: "fonoa", outcome: :miss})
      expect(counter).to have_received(:increment).with({provider: "fonoa", outcome: :hit})
    end

    it "does not store a refusal" do
      cache_service.call { nil }

      expect(cache.read(cache_service.cache_key)).to be_nil
    end

    context "when the TTL is configured" do
      before do
        allow(ENV).to receive(:[]).and_call_original
        allow(ENV).to receive(:[]).with("LAGO_FONOA_DRAFT_TAXES_CACHE_TTL_SECONDS").and_return("60")
        allow(cache).to receive(:write).and_call_original
      end

      it "uses it" do
        cache_service.call { calculation }

        expect(cache).to have_received(:write).with(cache_service.cache_key, calculation, expires_in: 60.seconds)
      end
    end

    context "when the TTL is zero" do
      before do
        allow(ENV).to receive(:[]).and_call_original
        allow(ENV).to receive(:[]).with("LAGO_FONOA_DRAFT_TAXES_CACHE_TTL_SECONDS").and_return("0")
      end

      it "does not cache" do
        cache_service.call { calculation }

        expect(cache.read(cache_service.cache_key)).to be_nil
      end
    end

    context "without a TTL variable" do
      before { allow(cache).to receive(:write).and_call_original }

      it "keeps the answer for a day" do
        cache_service.call { calculation }

        expect(cache).to have_received(:write).with(cache_service.cache_key, calculation, expires_in: 1.day)
      end
    end
  end
end
