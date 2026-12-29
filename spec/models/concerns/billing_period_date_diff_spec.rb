# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillingPeriodDateDiff do
  describe "#date_diff_with_timezone" do
    subject(:date_diff_with_timezone) { record.date_diff_with_timezone(from_datetime, to_datetime) }

    let(:from_datetime) { Time.zone.parse("2023-08-31T23:10:00") }
    let(:to_datetime) { Time.zone.parse("2023-09-30T22:59:59") }
    let(:customer) { create(:customer, timezone: "Europe/Paris") }
    let(:record) { create(:subscription, customer:, plan:) }
    let(:plan) { create(:plan) }

    it "returns the number of days between the two datetimes in the customer timezone" do
      expect(date_diff_with_timezone).to eq(30)
    end

    context "with a timezone" do
      subject(:date_diff_with_timezone) { record.date_diff_with_timezone(from_datetime, to_datetime, timezone: "UTC") }

      # 2023-10-01 00:00Z to 2023-10-31 00:30Z is 30 days and 30 minutes.
      let(:from_datetime) { Time.zone.parse("2023-10-01T00:00:00") }
      let(:to_datetime) { Time.zone.parse("2023-10-31T00:30:00") }

      it "returns the number of days between the two datetimes in that timezone" do
        # UTC has no offset change: 30 days and 30 minutes, rounded up to 31.
        expect(date_diff_with_timezone).to eq(31)
        # Paris, the customer timezone, moves from UTC+2 to UTC+1 on 29 October, which removes an hour:
        # 29 days 23:30, rounded up to 30.
        expect(record.date_diff_with_timezone(from_datetime, to_datetime)).to eq(30)
      end
    end

    context "with terminated and upgraded subscription" do
      let(:record) do
        create(
          :subscription,
          customer:,
          plan:,
          terminated_at: Time.zone.parse("2023-09-30T22:59:59")
        )
      end

      before do
        record.terminated!
        create(:subscription, customer:, plan:, previous_subscription_id: record.id)
      end

      it "removes the first day billed by the new subscription" do
        expect(date_diff_with_timezone).to eq(29)
      end
    end

    context "with a contract" do
      let(:record) { create(:contract, customer:, organization: customer.organization) }

      it "returns the number of days between the two datetimes in the customer timezone" do
        expect(date_diff_with_timezone).to eq(30)
      end
    end
  end
end
