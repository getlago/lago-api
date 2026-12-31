# frozen_string_literal: true

require "rails_helper"

RSpec.describe "config/database.yml" do # rubocop:disable RSpec/DescribeClass
  %w[staging production].each do |env|
    context "with the ClickHouse database in #{env}" do
      subject(:read_timeout) do
        Rails.application.config_for(Rails.root.join("config/database.yml"), env:).dig(:clickhouse, :read_timeout)
      end

      around do |example|
        original = ENV["LAGO_CLICKHOUSE_READ_TIMEOUT"]
        ENV["LAGO_CLICKHOUSE_READ_TIMEOUT"] = value
        example.run
        ENV["LAGO_CLICKHOUSE_READ_TIMEOUT"] = original
      end

      context "without a read timeout" do
        let(:value) { nil }

        it { is_expected.to eq(60) }
      end

      context "with an empty read timeout" do
        let(:value) { "" }

        it { is_expected.to eq(60) }
      end

      context "with a read timeout" do
        let(:value) { "330" }

        it { is_expected.to eq(330) }
      end
    end
  end
end
