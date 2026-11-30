# frozen_string_literal: true

require "rails_helper"

RSpec.describe Clickhouse::EventsRaw, clickhouse: true do
  subject(:event) { build(:clickhouse_events_raw, organization:, subscription:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:subscription) { create(:subscription, organization:, customer:, started_at: 1.day.ago) }

  describe "#customer" do
    it "is the customer of the subscription" do
      expect(event.customer).to eq(customer)
      expect(event.customer_id).to eq(customer.id)
    end

    context "without a subscription" do
      subject(:event) { build(:clickhouse_events_raw, organization:, external_subscription_id: "unknown") }

      it { expect(event.customer).to be_nil }
    end
  end
end
