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

  # Two lines, answered in another order than sent.
  let(:line) { payload[:transaction][:items].first }
  let(:two_line_payload) { with_items([line.merge(id: "fee_1"), line.merge(id: "fee_2", unit_price: JSON::Fragment.new("50.0"))]) }
  let(:refreshed_payload) { with_items([line.merge(id: "new_1"), line.merge(id: "new_2", unit_price: JSON::Fragment.new("50.0"))]) }
  let(:two_line_calculation) do
    items = [{"id" => "fee_2", "indirect_tax_amount" => "10.00"}, {"id" => "fee_1", "indirect_tax_amount" => "20.00"}]
    {"data" => {"id" => "calc_1", "result" => {"total_net" => BigDecimal("150"), "items" => items}}}
  end

  def with_items(items)
    payload.merge(transaction: payload[:transaction].merge(items:))
  end

  def key_for(payload)
    described_class.new(integration:, payload:).cache_key
  end

  before do
    allow(Rails).to receive(:cache).and_return(cache)
    allow(counter).to receive(:increment)
  end

  describe "#cache_key" do
    it "is scoped to the integration and its last update" do
      expect(cache_service.cache_key).to match(
        %r{\Afonoa-draft-taxes/1/#{integration.id}/#{Regexp.escape(integration.updated_at.utc.iso8601(6))}/\h{64}\z}
      )
    end

    it "changes with the request body" do
      [
        {supplier: {country: "de"}},
        {customer: {country: "de"}},
        {transaction: {currency: "USD"}},
        {transaction: {date: "2027-01-02T00:00:00+01:00"}},
        {transaction: {description: "lago_invoice:1"}}
      ].each do |change|
        expect(key_for(payload.deep_merge(change))).not_to eq(cache_service.cache_key), "same key with #{change}"
      end
    end

    it "ignores the item ids" do
      expect(key_for(refreshed_payload)).to eq(key_for(two_line_payload))
    end

    it "changes with the amount of a line" do
      expect(key_for(with_items([line.merge(unit_price: JSON::Fragment.new("100.01"))]))).not_to eq(cache_service.cache_key)
    end

    it "changes with the tax category of a line" do
      expect(key_for(with_items([line.merge(tax_category_code: "other")]))).not_to eq(cache_service.cache_key)
    end

    it "changes with the order of the lines" do
      expect(key_for(with_items(two_line_payload[:transaction][:items].reverse))).not_to eq(key_for(two_line_payload))
    end

    it "changes when a new environment is saved" do
      key = cache_service.cache_key
      travel(1.second) { integration.update!(environment: "production") }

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

    it "puts the ids of the current request on the items they belong to" do
      answer = two_line_calculation.deep_dup
      expect(described_class.new(integration:, payload: two_line_payload).call { answer }).to eq(two_line_calculation)

      refreshed = described_class.new(integration:, payload: refreshed_payload)
      expected = two_line_calculation.deep_dup
      expected["data"]["result"]["items"] = [
        {"id" => "new_2", "indirect_tax_amount" => "10.00"},
        {"id" => "new_1", "indirect_tax_amount" => "20.00"}
      ]

      expect(refreshed.call { raise "Fonoa was called" }).to eq(expected)
      expect(refreshed.read).to eq(expected)
    end

    it "does not store a nil answer" do
      cache_service.call { nil }

      expect(cache.exist?(cache_service.cache_key)).to be(false)
    end

    it "does not store an answer that is not a calculation" do
      cache_service.call { [] }

      expect(cache.exist?(cache_service.cache_key)).to be(false)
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
