# frozen_string_literal: true

require "rails_helper"

RSpec.describe Clickhouse::ApiLog, clickhouse: true do
  subject(:api_log) { create(:clickhouse_api_log) }

  let_it_be(:organization) { create_default(:organization) }

  it { is_expected.to belong_to(:organization) }
  it { is_expected.to belong_to(:api_key) }

  it "reads the api_logs table, which has no primary key" do
    expect(described_class.table_name).to eq("api_logs")
    expect(described_class.primary_key).to be_nil
  end

  describe "#ensure_request_id" do
    it "sets the request_id if it is not set" do
      expect(api_log.request_id).to be_present
    end
  end
end
