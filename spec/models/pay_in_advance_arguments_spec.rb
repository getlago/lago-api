# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayInAdvanceArguments do
  let(:organization) { create(:organization) }
  let(:charge) { create(:standard_charge, :pay_in_advance, organization:) }
  let(:timestamp) { Time.zone.parse("2026-09-17 15:00:00") }
  let(:subscription) { create(:subscription, organization:, started_at: timestamp - 1.month).reload }
  let(:event) do
    create(
      :event,
      organization:,
      external_subscription_id: subscription.external_id,
      timestamp:
    )
  end
  let(:common_event) { Events::CommonFactory.new_instance(source: event) }
  let(:billing_at) { event.timestamp }
  let(:date_service) do
    Subscriptions::DatesService.new_instance(
      subscription,
      billing_at,
      current_usage: true
    )
  end
  let(:boundaries) do
    BillingPeriodBoundaries.new(
      from_datetime: date_service.from_datetime,
      to_datetime: date_service.to_datetime,
      charges_from_datetime: date_service.charges_from_datetime,
      charges_to_datetime: date_service.charges_to_datetime,
      charges_duration: date_service.charges_duration_in_days,
      timestamp: billing_at
    )
  end
  let(:metered_item) do
    Fees::ChargeService::MeteredItem.from_charge(
      charge:, boundaries:, event: common_event
    )
  end

  describe "#metered_item" do
    it "uses the supplied metered item instead of legacy arguments" do
      arguments = described_class.new(metered_item:, charge: nil, event: nil)

      expect(arguments.metered_item).to equal(metered_item)
    end

    it "builds a metered item from legacy arguments" do
      arguments = described_class.new(charge:, event:)

      expect(arguments.metered_item.charge).to eq(charge)
      expect(arguments.metered_item.event.timestamp).to eq(event.timestamp)
      expect(arguments.metered_item.boundaries).to have_attributes(
        from_datetime: boundaries.from_datetime,
        to_datetime: boundaries.to_datetime,
        charges_from_datetime: boundaries.charges_from_datetime,
        charges_to_datetime: boundaries.charges_to_datetime,
        charges_duration: boundaries.charges_duration,
        timestamp: boundaries.timestamp
      )
    end

    it "deserializes a metered item payload through its ActiveJob serializer" do
      serialized_metered_item = ActiveJob::Arguments.serialize([metered_item]).first
      arguments = described_class.new(metered_item: serialized_metered_item)

      expect(arguments.metered_item).to have_attributes(
        charge:,
        boundaries: have_attributes(
          from_datetime: boundaries.from_datetime,
          to_datetime: boundaries.to_datetime,
          charges_from_datetime: boundaries.charges_from_datetime,
          charges_to_datetime: boundaries.charges_to_datetime,
          charges_duration: boundaries.charges_duration,
          timestamp: boundaries.timestamp
        ),
        event: have_attributes(timestamp: event.timestamp)
      )
    end
  end

  describe "#lock_key_arguments" do
    it "returns the charge pricing source and event identity arguments" do
      arguments = described_class.new(metered_item:)

      expect(arguments.lock_key_arguments).to eq(
        [
          charge,
          event.organization_id,
          event.external_subscription_id,
          event.transaction_id
        ]
      )
    end

    context "with a billing segment metered item" do
      let(:billing_segment) { create(:billing_segment, organization:) }
      let(:segment_metered_item) do
        Fees::ChargeService::MeteredItem.from_billing_segment(
          billing_segment:,
          event: common_event
        )
      end

      it "returns the billing segment pricing source and event identity arguments" do
        arguments = described_class.new(metered_item: segment_metered_item)

        expect(arguments.lock_key_arguments).to eq(
          [
            billing_segment.contract_rate_card,
            event.organization_id,
            event.external_subscription_id,
            event.transaction_id
          ]
        )
      end

      context "when the metered item is serialized" do
        let(:serialized_metered_item) { ActiveJob::Arguments.serialize([segment_metered_item]).first }

        it "resolves the contract rate card for the lock key" do
          arguments = described_class.new(metered_item: serialized_metered_item)

          expect(arguments.lock_key_arguments).to eq(
            [
              billing_segment.contract_rate_card,
              event.organization_id,
              event.external_subscription_id,
              event.transaction_id
            ]
          )
        end
      end
    end
  end

  describe "#billing_context" do
    it "uses the event subscription" do
      expect(described_class.new(metered_item:).billing_context.subscription).to eq(subscription)
    end

    context "with a billing segment metered item" do
      let(:billing_segment) { build_stubbed(:billing_segment, organization:) }
      let(:segment_metered_item) do
        Fees::ChargeService::MeteredItem.from_billing_segment(billing_segment:, event: common_event)
      end

      it "uses the billing segment contract" do
        expect(described_class.new(metered_item: segment_metered_item).billing_context.contract)
          .to eq(billing_segment.contract)
      end

      context "when the segment card captured another timezone than its customer's" do
        let(:customer) { build_stubbed(:customer, organization:, timezone: "America/New_York") }
        let(:contract) { build_stubbed(:contract, organization:, customer:) }
        let(:billing_timezone) { "Asia/Tokyo" }
        let(:contract_rate_card) { build_stubbed(:contract_rate_card, organization:, contract:, billing_timezone:) }
        let(:billing_segment) { build_stubbed(:billing_segment, organization:, customer:, contract:, contract_rate_card:) }

        it "uses the card timezone" do
          expect(described_class.new(metered_item: segment_metered_item).billing_context)
            .to have_attributes(contract:, timezone: "Asia/Tokyo")
        end

        context "with a legacy card" do
          let(:billing_timezone) { nil }

          it "falls back to the customer timezone" do
            expect(described_class.new(metered_item: segment_metered_item).billing_context.timezone)
              .to eq("America/New_York")
          end
        end
      end
    end
  end
end
