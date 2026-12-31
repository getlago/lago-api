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

  context "with a subclass that defines every hook" do
    subject(:cache_service) { subclass.new(integration:, payload: {amount: 100}) }

    let(:subclass) do
      Class.new(described_class) do
        private

        def provider = "test"

        def cache_key_version = "1"

        def ttl_variable = "LAGO_TEST_DRAFT_TAXES_CACHE_TTL_SECONDS"

        def payload_digest = Digest::SHA256.hexdigest(payload.to_json)

        def cacheable?(answer) = answer.present?
      end
    end
    let(:counter) { Yabeda.tax_providers.draft_taxes_cache_total }
    let(:cache) { ActiveSupport::Cache::MemoryStore.new }
    let(:answer) { {"taxes" => 20} }

    before do
      allow(Rails).to receive(:cache).and_return(cache)
      allow(counter).to receive(:increment)
    end

    it "serves a stored answer and counts the miss and the hit" do
      cache_service.call { answer }

      expect(cache_service.call { raise "the provider was called" }).to eq(answer)
      expect(counter).to have_received(:increment).with({provider: "test", outcome: :miss}).once
      expect(counter).to have_received(:increment).with({provider: "test", outcome: :hit}).once
    end

    it "keeps an answer for one day when the TTL variable is not set" do
      freeze_time
      cache_service.call { answer }

      travel(1.day - 1.minute)
      expect(cache_service.read).to eq(answer)

      travel(2.minutes)
      expect(cache_service.read).to be_nil
    end

    context "when the TTL is set to zero after an answer was stored" do
      before do
        cache_service.call { answer }
        allow(ENV).to receive(:[]).and_call_original
        allow(ENV).to receive(:[]).with("LAGO_TEST_DRAFT_TAXES_CACHE_TTL_SECONDS").and_return("0")
      end

      it "stops serving the stored answer" do
        disabled_service = subclass.new(integration:, payload: {amount: 100})

        expect(disabled_service.cache_key).to eq(cache_service.cache_key)
        expect(disabled_service.read).to be_nil
        expect(disabled_service.call { {"taxes" => 25} }).to eq({"taxes" => 25})
      end
    end
  end
end
