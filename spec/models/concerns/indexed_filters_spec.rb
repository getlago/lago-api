# frozen_string_literal: true

require "rails_helper"

# Exercised through Product, whose filters billing looks up once per segment.
RSpec.describe IndexedFilters do
  let(:product) { create(:product) }
  let(:builds) { [] }

  def filter_index
    product.filter_index { Object.new.tap { builds << it } }
  end

  before { create(:product_filter, product:, organization: product.organization) }

  context "when the filters are loaded" do
    before { product.filters.load }

    it "builds the index once" do
      expect(filter_index).to equal(filter_index)
      expect(builds.size).to eq(1)
    end

    it "builds it again once the filters are reloaded" do
      first = filter_index
      product.filters.reload

      expect(filter_index).not_to equal(first)
      expect(builds.size).to eq(2)
    end

    it "builds it again once a filter is added to the loaded filters" do
      first = filter_index
      product.filters << create(:product_filter, product:, organization: product.organization)

      expect(filter_index).not_to equal(first)
      expect(builds.size).to eq(2)
    end
  end

  context "when the filters are not loaded" do
    it "builds the index on every call without caching the association" do
      filter_index
      filter_index

      expect(builds.size).to eq(2)
      expect(product.association_cached?(:filters)).to be(false)
    end
  end
end
