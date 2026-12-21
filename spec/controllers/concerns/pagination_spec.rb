# frozen_string_literal: true

# rubocop:disable RSpec/VerifiedDoubles
require "rails_helper"

RSpec.describe Pagination do
  subject(:result) { instance.pagination_metadata(records) }

  let(:instance) { dummy_class.new }
  let(:dummy_class) do
    Class.new do
      include Pagination

      attr_writer :params

      public :_count_total, :pagination_metadata

      # The request params, which the page_number and page_size helpers read.
      def params
        @params || ActionController::Parameters.new(page: "1", per_page: "10")
      end
    end
  end
  let(:cache) { ActiveSupport::Cache::MemoryStore.new }
  let(:records) { double("records", total_count: 25, current_page: 2, limit_value: 10) }
  let(:key) { "invoices" }
  let(:organization_id) { SecureRandom.uuid }

  before { allow(Rails).to receive(:cache).and_return(cache) }

  context "when records are present" do
    it "returns correct metadata" do
      expect(result).to eq(
        "current_page" => 2,
        "next_page" => 3,
        "prev_page" => 1,
        "total_pages" => 3,
        "total_count" => 25
      )
    end
  end

  context "when on the first page" do
    let(:records) { double("records", total_count: 25, current_page: 1, limit_value: 10) }

    it "returns nil for prev_page" do
      expect(result["prev_page"]).to be_nil
    end
  end

  context "when on the last page" do
    let(:records) { double("records", total_count: 25, current_page: 3, limit_value: 10) }

    it "returns nil for next_page" do
      expect(result["next_page"]).to be_nil
    end
  end

  context "when total_count is zero" do
    let(:records) { double("records", total_count: 0) }

    it "returns zeroed metadata" do
      expect(result).to eq(
        "current_page" => 0,
        "next_page" => nil,
        "prev_page" => nil,
        "total_pages" => 0,
        "total_count" => 0
      )
    end
  end

  context "when count is cached" do
    subject(:result) { instance.pagination_metadata(records, key:, organization_id:, params:) }

    let(:params) { {"per_page" => "10", "page" => "1", "status" => "active"}.with_indifferent_access }
    let(:records) { double("records", length: 10, current_page: 1, limit_value: 10) }

    before do
      travel_to(Time.zone.parse("2026-12-15T10:00:00Z"))
      instance._count_total(key:, organization_id:, params:) { 99 }
      travel(1.minute)
    end

    it "uses cached count instead of records.total_count" do
      expect(result["total_count"]).to eq(99)
      expect(result["total_pages"]).to eq(10)
      expect(result["total_count_cached_at"]).to eq("2026-12-15T10:00:00Z")
    end

    context "when the page is short" do
      let(:records) { double("records", length: 3, total_count: 3, current_page: 1, limit_value: 10) }

      before { travel(2.minutes) }

      it "re-calculates from records" do
        expect(result["total_count"]).to eq(3)
        expect(result["total_pages"]).to eq(1)
        expect(result["next_page"]).to be_nil
        expect(result["total_count_cached_at"]).to eq("2026-12-15T10:03:00Z")
      end
    end
  end

  context "when cache is stale on the last page" do
    subject(:result) { instance.pagination_metadata(records, key:, organization_id:, params: query_params) }

    let(:query_params) { {"per_page" => "10", "page" => "10", "status" => "active"}.with_indifferent_access }
    let(:records) { double("records", current_page: 10, limit_value: 10) }

    before do
      travel_to(Time.zone.parse("2026-12-15T10:00:00Z"))
      instance._count_total(key: "invoices", organization_id:, params: query_params.merge("page" => "1")) { 99 }
      instance.params = ActionController::Parameters.new(query_params)
      travel(1.minute)

      # The count takes 3 seconds.
      allow(records).to receive(:total_count) do
        travel(3.seconds)
        105
      end
    end

    it "re-calculates from records, stamped with the time the count started" do
      expect(result["total_count"]).to eq(105)
      expect(result["total_pages"]).to eq(11)
      expect(result["total_count_cached_at"]).to eq("2026-12-15T10:01:00Z")
    end
  end

  context "when records do not respond to limit_value" do
    let(:records) { double("records", total_count: 25, current_page: 2, total_pages: 3, next_page: 3, prev_page: 1) }

    it "uses precomputed pagination attributes" do
      expect(result).to eq(
        "current_page" => 2,
        "next_page" => 3,
        "prev_page" => 1,
        "total_pages" => 3,
        "total_count" => 25
      )
    end
  end

  context "when nested params are in different order" do
    let(:organization_id) { SecureRandom.uuid }

    it "hits the same cache entry" do
      params_asc = {"per_page" => "10", "page" => "1", "metadata" => {"a" => "1", "b" => "2"}}.with_indifferent_access
      instance._count_total(key: "invoices", organization_id:, params: params_asc) { 77 }

      params_desc = {"metadata" => {"b" => "2", "a" => "1"}, "page" => "1", "per_page" => "10"}.with_indifferent_access
      records = double("records", length: 10, current_page: 1, limit_value: 10)
      result = instance.pagination_metadata(records, key:, organization_id:, params: params_desc)
      expect(result["total_count"]).to eq(77)
    end
  end

  context "when records are backed by a ClickHouse relation" do
    let(:records) do
      double("records", klass: Clickhouse::EventsRaw, current_page: 2, limit_value: 10)
    end

    context "when the count query drops the connection once" do
      before do
        call_count = 0
        allow(records).to receive(:total_count) do
          call_count += 1
          raise ActiveRecord::ActiveRecordError, "Response: end of file reached" if call_count == 1

          25
        end
      end

      it "retries the count and returns correct metadata" do
        expect(result["total_count"]).to eq(25)
        expect(records).to have_received(:total_count).twice
      end
    end

    context "when the count query keeps failing" do
      before do
        allow(records).to receive(:total_count)
          .and_raise(ActiveRecord::ActiveRecordError, "Response: end of file reached")
      end

      it "raises after exhausting retries" do
        expect { result }.to raise_error(ActiveRecord::ActiveRecordError)
        expect(records).to have_received(:total_count).exactly(3).times
      end
    end
  end

  context "with different filter params" do
    let(:organization_id) { SecureRandom.uuid }

    it "does not share cache across different queries" do
      params = {"per_page" => "10", "page" => "1", "status" => "active"}.with_indifferent_access
      instance._count_total(key: "invoices", organization_id:, params:) { 99 }
      records = double("records", length: 10, current_page: 1, limit_value: 10)
      result = instance.pagination_metadata(records, key:, organization_id:, params:)
      expect(result["total_count"]).to eq(99)

      params = {"per_page" => "10", "page" => "1", "status" => "draft"}.with_indifferent_access
      records = double("records", total_count: 5, current_page: 1, limit_value: 10)
      result = instance.pagination_metadata(records, key:, organization_id:, params:)
      expect(result["total_count"]).to eq(5)
    end
  end

  describe "#default_max_page_size" do
    subject(:default_max_page_size) { instance.send(:default_max_page_size) }

    let(:max_page_size_env) { nil }

    before do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("LAGO_API_PAGINATION_MAX_PAGE_SIZE").and_return(max_page_size_env)
    end

    context "when the env var is unset" do
      it { expect(default_max_page_size).to eq(200) }
    end

    context "when the env var is a positive integer" do
      let(:max_page_size_env) { "300" }

      it { expect(default_max_page_size).to eq(300) }
    end

    %w[0 -5 abc 0x10].each do |invalid_value|
      context "when the env var is #{invalid_value.inspect}" do
        let(:max_page_size_env) { invalid_value }

        it { expect(default_max_page_size).to eq(200) }
      end
    end
  end
end
# rubocop:enable RSpec/VerifiedDoubles
