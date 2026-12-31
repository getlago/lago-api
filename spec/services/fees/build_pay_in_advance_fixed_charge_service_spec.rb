# frozen_string_literal: true

require "rails_helper"

RSpec.describe Fees::BuildPayInAdvanceFixedChargeService, :premium do
  subject(:result) do
    described_class.call(subscription:, fixed_charge:, fixed_charge_event:, timestamp:)
  end

  let_it_be(:organization) { create(:organization) }
  let(:customer) { create_default(:customer, organization:) }
  let(:subscription) do
    create(
      :subscription,
      organization:,
      customer:,
      plan:,
      status: :active,
      started_at: Time.zone.parse("2024-03-01")
    )
  end
  let(:fixed_charge) do
    create(
      :fixed_charge,
      plan:,
      add_on:,
      units: 10,
      properties: {amount: "10"},
      prorated: false,
      pay_in_advance: true
    )
  end
  let(:timestamp) { Time.zone.parse("2024-03-15").to_i }

  let_it_be(:plan, refind: true) { create(:plan, organization:, interval: "monthly", pay_in_advance: true) }
  let_it_be(:add_on, refind: true) { create(:add_on, organization:) }

  context "when there are no existing fees (fixed charge added)" do
    let(:fixed_charge_event) do
      create(
        :fixed_charge_event,
        subscription:,
        fixed_charge:,
        units: 10,
        timestamp: Time.zone.at(timestamp)
      )
    end

    it "creates a fee for all units" do
      expect(result).to be_success
      expect(result.fee).to be_present
      expect(result.fee.units).to eq(10)
      expect(result.fee.amount_cents).to eq(10_000) # 10 units * $10 = $100
    end

    context "when the subscription has its own billing entity" do
      let(:billing_entity) { create(:billing_entity, organization:) }
      let(:subscription) do
        create(
          :subscription,
          organization:,
          customer:,
          plan:,
          billing_entity:,
          status: :active,
          started_at: Time.zone.parse("2024-03-01")
        )
      end

      it "assigns the billing entity of the subscription" do
        expect(billing_entity).not_to eq(organization.default_billing_entity)
        expect(result.fee.billing_entity_id).to eq(billing_entity.id)
      end
    end

    context "when the plan is in USD" do
      let(:customer) { create_default(:customer, organization:, currency: "USD") }
      let(:plan) { create(:plan, organization:, interval: "monthly", pay_in_advance: true, amount_currency: "USD") }

      it "creates the fee in the currency of the plan" do
        expect(result.fee.amount_currency).to eq("USD")
        expect(result.fee.amount_cents).to eq(10_000) # 10 units * $10 = $100
      end
    end
  end

  context "when units increase (delta is positive)" do
    let(:boundaries) {
      Subscriptions::DatesService.fixed_charge_pay_in_advance_interval(timestamp, subscription)
    }

    let(:existing_fee) do
      create(
        :fee,
        organization:,
        subscription:,
        fixed_charge:,
        fee_type: :fixed_charge,
        units: 10,
        amount_cents: 10_000,
        properties: {
          "fixed_charges_from_datetime" => boundaries[:fixed_charges_from_datetime].iso8601(3),
          "fixed_charges_to_datetime" => boundaries[:fixed_charges_to_datetime].iso8601(3)
        }
      )
    end

    let(:fixed_charge_event) do
      create(
        :fixed_charge_event,
        subscription:,
        fixed_charge:,
        units: 15,
        timestamp: Time.zone.at(timestamp)
      )
    end

    before do
      existing_fee
    end

    it "creates a fee for only the delta units" do
      expect(result).to be_success
      expect(result.fee).to be_present
      expect(result.fee.units).to eq(5) # 15 - 10 = 5 delta units
      expect(result.fee.amount_cents).to eq(5_000) # 5 units * $10 = $50
    end

    it "stores the boundaries of the billing period" do
      expect(result.fee.properties).to eq(
        "from_datetime" => "2024-03-01T00:00:00.000Z",
        "to_datetime" => "2024-03-31T23:59:59.999Z",
        "charges_from_datetime" => nil,
        "charges_to_datetime" => nil,
        "charges_duration" => nil,
        "timestamp" => "2024-03-15T00:00:00.000Z",
        "fixed_charges_from_datetime" => "2024-03-01T00:00:00.000Z",
        "fixed_charges_to_datetime" => "2024-03-31T23:59:59.999Z",
        "fixed_charges_duration" => 31 # days of March
      )
    end

    context "when the delta amount lands on half a cent" do
      let(:fixed_charge) do
        create(:fixed_charge, plan:, add_on:, units: 10, properties: {amount: "0.3325"}, prorated: false, pay_in_advance: true)
      end
      let(:fixed_charge_event) do
        create(:fixed_charge_event, subscription:, fixed_charge:, units: 12, timestamp: Time.zone.at(timestamp))
      end

      it "derives the unit amount from the rounded total" do
        expect(result).to be_success
        expect(result.fee).to have_attributes(
          organization:,
          billing_entity_id: customer.billing_entity_id,
          subscription:,
          fixed_charge:,
          invoiceable: fixed_charge,
          fee_type: "fixed_charge",
          units: 2, # 12 - 10 already paid
          total_aggregated_units: 2,
          amount_cents: 67, # 2 * 33.25 = 66.5
          precise_amount_cents: 66.5,
          unit_amount_cents: 34, # 67 / 2 = 33.5, the price of 33.25 alone rounds to 33
          precise_unit_amount: BigDecimal("0.3325"),
          amount_currency: "EUR",
          payment_status: "pending",
          taxes_amount_cents: 0,
          taxes_precise_amount_cents: 0,
          amount_details: {},
          pay_in_advance: true
        )
      end
    end
  end

  context "when units decrease (delta is negative)" do
    let(:boundaries) do
      Subscriptions::DatesService.fixed_charge_pay_in_advance_interval(timestamp, subscription)
    end

    let(:existing_fee) do
      create(
        :fee,
        organization:,
        subscription:,
        fixed_charge:,
        fee_type: :fixed_charge,
        units: 10,
        amount_cents: 10_000,
        properties: {
          "fixed_charges_from_datetime" => boundaries[:fixed_charges_from_datetime].iso8601(3),
          "fixed_charges_to_datetime" => boundaries[:fixed_charges_to_datetime].iso8601(3)
        }
      )
    end

    let(:fixed_charge_event) do
      create(
        :fixed_charge_event,
        subscription:,
        fixed_charge:,
        units: 5,
        timestamp: Time.zone.at(timestamp)
      )
    end

    before do
      existing_fee
    end

    it "creates a zero-amount fee (no refund)" do
      expect(result).to be_success
      expect(result.fee).to be_present
      expect(result.fee.units).to eq(0)
      expect(result.fee.amount_cents).to eq(0)
    end

    it "sets the same attributes as a delta fee, with zero amounts" do
      expect(result.fee).to have_attributes(
        organization:,
        billing_entity_id: customer.billing_entity_id,
        subscription:,
        fixed_charge:,
        invoiceable: fixed_charge,
        fee_type: "fixed_charge",
        units: 0,
        total_aggregated_units: 0,
        amount_cents: 0,
        precise_amount_cents: 0,
        unit_amount_cents: 0,
        precise_unit_amount: 0,
        amount_currency: "EUR",
        payment_status: "pending",
        taxes_amount_cents: 0,
        taxes_precise_amount_cents: 0,
        amount_details: {},
        pay_in_advance: true,
        properties: {
          "from_datetime" => "2024-03-01T00:00:00.000Z",
          "to_datetime" => "2024-03-31T23:59:59.999Z",
          "charges_from_datetime" => nil,
          "charges_to_datetime" => nil,
          "charges_duration" => nil,
          "timestamp" => "2024-03-15T00:00:00.000Z",
          "fixed_charges_from_datetime" => "2024-03-01T00:00:00.000Z",
          "fixed_charges_to_datetime" => "2024-03-31T23:59:59.999Z",
          "fixed_charges_duration" => 31
        }
      )
    end
  end

  context "when units stay the same (delta is zero)" do
    let(:boundaries) do
      Subscriptions::DatesService.fixed_charge_pay_in_advance_interval(timestamp, subscription)
    end

    let(:existing_fee) do
      create(
        :fee,
        organization:,
        subscription:,
        fixed_charge:,
        fee_type: :fixed_charge,
        units: 10,
        amount_cents: 10_000,
        properties: {
          "fixed_charges_from_datetime" => boundaries[:fixed_charges_from_datetime].iso8601(3),
          "fixed_charges_to_datetime" => boundaries[:fixed_charges_to_datetime].iso8601(3)
        }
      )
    end

    let(:fixed_charge_event) do
      create(
        :fixed_charge_event,
        subscription:,
        fixed_charge:,
        units: 10,
        timestamp: Time.zone.at(timestamp)
      )
    end

    before do
      existing_fee
    end

    it "creates a zero-amount fee (no refund)" do
      expect(result).to be_success
      expect(result.fee).to be_present
      expect(result.fee.units).to eq(0)
      expect(result.fee.amount_cents).to eq(0)
    end
  end

  context "when there are multiple previous fees in the billing period" do
    let(:boundaries) do
      Subscriptions::DatesService.fixed_charge_pay_in_advance_interval(timestamp, subscription)
    end

    let(:first_fee) do
      create(
        :fee,
        organization:,
        subscription:,
        fixed_charge:,
        fee_type: :fixed_charge,
        units: 10,
        amount_cents: 10_000,
        properties: {
          "fixed_charges_from_datetime" => boundaries[:fixed_charges_from_datetime].iso8601(3),
          "fixed_charges_to_datetime" => boundaries[:fixed_charges_to_datetime].iso8601(3)
        }
      )
    end

    let(:second_fee) do
      create(
        :fee,
        organization:,
        subscription:,
        fixed_charge:,
        fee_type: :fixed_charge,
        units: 5, # Delta from first increase (10 -> 15 = 5)
        amount_cents: 5_000,
        properties: {
          "fixed_charges_from_datetime" => boundaries[:fixed_charges_from_datetime].iso8601(3),
          "fixed_charges_to_datetime" => boundaries[:fixed_charges_to_datetime].iso8601(3)
        }
      )
    end

    let(:fixed_charge_event) do
      # Increasing from 15 to 20
      create(
        :fixed_charge_event,
        subscription:,
        fixed_charge:,
        units: 20,
        timestamp: Time.zone.at(timestamp)
      )
    end

    before do
      first_fee
      second_fee
    end

    it "calculates delta from total already paid units" do
      expect(result).to be_success
      expect(result.fee).to be_present
      # Already paid: 10 + 5 = 15, new units: 20, delta: 5
      expect(result.fee.units).to eq(5)
      expect(result.fee.amount_cents).to eq(5_000)
    end
  end

  context "when there are multiple previous fees with decrease in the billing period" do
    let(:boundaries) do
      Subscriptions::DatesService.fixed_charge_pay_in_advance_interval(timestamp, subscription)
    end

    let(:first_fee) do
      create(
        :fee,
        organization:,
        subscription:,
        fixed_charge:,
        fee_type: :fixed_charge,
        units: 10,
        amount_cents: 10_000,
        properties: {
          "fixed_charges_from_datetime" => boundaries[:fixed_charges_from_datetime].iso8601(3),
          "fixed_charges_to_datetime" => boundaries[:fixed_charges_to_datetime].iso8601(3)
        }
      )
    end

    let(:second_fee) do
      create(
        :fee,
        organization:,
        subscription:,
        fixed_charge:,
        fee_type: :fixed_charge,
        units: 0, # Delta from decrease (10 -> 5 = -5)
        amount_cents: 0,
        properties: {
          "fixed_charges_from_datetime" => boundaries[:fixed_charges_from_datetime].iso8601(3),
          "fixed_charges_to_datetime" => boundaries[:fixed_charges_to_datetime].iso8601(3)
        }
      )
    end

    let(:fixed_charge_event) do
      # Increasing from 5 to 20
      create(
        :fixed_charge_event,
        subscription:,
        fixed_charge:,
        units: 20,
        timestamp: Time.zone.at(timestamp)
      )
    end

    before do
      first_fee
      second_fee
    end

    it "calculates delta from total already paid units" do
      expect(result).to be_success
      expect(result.fee).to be_present
      # Already paid: 10 + 0 = 10, new units: 20, delta: 10
      expect(result.fee.units).to eq(10)
      expect(result.fee.amount_cents).to eq(10_000)
    end
  end

  context "with prorated fixed charge" do
    let(:fixed_charge) do
      create(
        :fixed_charge,
        plan:,
        add_on:,
        units: 10,
        properties: {amount: "10"},
        prorated: true,
        pay_in_advance: true
      )
    end

    context "when there are no existing fees (fixed charge added mid-period)" do
      let(:timestamp) { Time.zone.parse("2024-03-15").to_i }

      let(:fixed_charge_event) do
        create(
          :fixed_charge_event,
          subscription:,
          fixed_charge:,
          units: 10,
          timestamp: Time.zone.at(timestamp)
        )
      end

      it "creates a prorated fee for all units" do
        # March has 31 days. From March 15 to March 31 is 17 days (31 - 15 + 1)
        # Proration coefficient = 17/31 ≈ 0.548
        # Amount = 10 units * $10 * (17/31) ≈ $54.84
        expect(result).to be_success
        expect(result.fee).to be_present
        expect(result.fee.units).to eq(10)
        expect(result.fee.amount_cents).to eq(5484) # 10 * 1000 * (17/31) = 5483.87 rounded to 5484
      end
    end

    context "when fixed charge is added on the first day of the billing period" do
      let(:timestamp) { Time.zone.parse("2024-03-01").to_i }

      let(:fixed_charge_event) do
        create(
          :fixed_charge_event,
          subscription:,
          fixed_charge:,
          units: 10,
          timestamp: Time.zone.at(timestamp)
        )
      end

      it "creates a fee with full amount (no proration)" do
        # March 1 to March 31 is 31 days
        # Proration coefficient = 31/31 = 1.0
        expect(result).to be_success
        expect(result.fee).to be_present
        expect(result.fee.units).to eq(10)
        expect(result.fee.amount_cents).to eq(10_000)
      end
    end

    context "when fixed charge is added on the last day of the billing period" do
      let(:timestamp) { Time.zone.parse("2024-03-31").to_i }

      let(:fixed_charge_event) do
        create(
          :fixed_charge_event,
          subscription:,
          fixed_charge:,
          units: 10,
          timestamp: Time.zone.at(timestamp)
        )
      end

      it "creates a minimally prorated fee" do
        # Only 1 day remaining in period
        # Proration coefficient = 1/31 ≈ 0.032
        # Amount = 10 * $10 * (1/31) ≈ $3.23
        expect(result).to be_success
        expect(result.fee).to be_present
        expect(result.fee.units).to eq(10)
        expect(result.fee.amount_cents).to eq(323) # 10 * 1000 * (1/31) = 322.58 rounded to 323
      end
    end

    context "when fixed charge is added in the last second of the billing period" do
      let(:timestamp) { Time.zone.parse("2024-03-31 23:59:59").to_i }
      let(:fixed_charge_event) do
        create(:fixed_charge_event, subscription:, fixed_charge:, units: 10, timestamp: Time.zone.at(timestamp))
      end

      it "bills the last day" do
        # March 31 is 1 day out of 31: 10 * 1000 * 1 / 31 = 322.58
        expect(result).to be_success
        expect(result.fee.amount_cents).to eq(323)
      end
    end

    context "when the customer is not in UTC" do
      let(:customer) { create(:customer, organization:, timezone:) }
      let(:fixed_charge_event) do
        create(:fixed_charge_event, subscription:, fixed_charge:, units: 10, timestamp: Time.zone.at(timestamp))
      end
      let(:subscription) do
        create(
          :subscription,
          organization:,
          customer:,
          plan:,
          status: :active,
          subscription_at: started_at,
          started_at:
        )
      end

      context "when the customer is behind UTC" do
        let(:timezone) { "America/Los_Angeles" }
        let(:started_at) { Time.find_zone(timezone).parse("2024-03-01 00:02") }

        context "when fixed charge is added mid-period" do
          let(:timestamp) { Time.find_zone(timezone).parse("2024-03-15 12:00").to_i }

          it "counts the remaining days in the customer timezone" do
            # March 15 to March 31 is 17 days out of 31: 10 * 1000 * 17 / 31 = 5483.87
            expect(result).to be_success
            expect(result.fee.amount_cents).to eq(5484)
          end
        end

        context "when fixed charge is added in the last second of the billing period" do
          let(:timestamp) { Time.find_zone(timezone).parse("2024-03-31 23:59:59").to_i }

          it "bills the last day" do
            # March 31 is 1 day out of 31: 10 * 1000 * 1 / 31 = 322.58
            expect(result).to be_success
            expect(result.fee.amount_cents).to eq(323)
          end
        end

        context "when a yearly period starts with the subscription" do
          let(:plan) { create(:plan, organization:, interval: "yearly") }
          let(:subscription) do
            create(
              :subscription,
              :anniversary,
              organization:,
              customer:,
              plan:,
              status: :active,
              subscription_at: started_at,
              started_at:
            )
          end
          let(:started_at) { Time.find_zone(timezone).parse("2026-12-14 00:02") }
          let(:timestamp) { (started_at + 1.second).to_i }

          it "creates a fee with full amount (no proration)" do
            # 2026-12-14 to 2027-12-13 is 365 days out of 365
            expect(result).to be_success
            expect(result.fee.amount_cents).to eq(10_000)
            expect(result.fee.properties["fixed_charges_to_datetime"]).to eq("2027-12-14T07:59:59.999Z")
            expect(result.fee.properties["fixed_charges_duration"]).to eq(365)
          end
        end
      end

      context "when the customer is ahead of UTC" do
        let(:timezone) { "Asia/Tokyo" }
        let(:started_at) { Time.find_zone(timezone).parse("2024-03-01 00:02") }

        context "when fixed charge is added on the first day of the billing period" do
          let(:timestamp) { Time.find_zone(timezone).parse("2024-03-01 08:00").to_i }

          it "creates a fee with full amount (no proration)" do
            # March 1 to March 31 is 31 days out of 31
            expect(result).to be_success
            expect(result.fee.amount_cents).to eq(10_000)
          end
        end

        context "when fixed charge is added mid-period" do
          let(:timestamp) { Time.find_zone(timezone).parse("2024-03-15 08:00").to_i }

          it "counts the remaining days in the customer timezone" do
            # March 15 to March 31 is 17 days out of 31: 10 * 1000 * 17 / 31 = 5483.87
            expect(result).to be_success
            expect(result.fee.amount_cents).to eq(5484)
          end
        end
      end
    end

    context "when units increase mid-period (delta is positive)" do
      let(:timestamp) { Time.zone.parse("2024-03-20").to_i }
      let(:boundaries) do
        Subscriptions::DatesService.fixed_charge_pay_in_advance_interval(timestamp, subscription)
      end

      let(:existing_fee) do
        create(
          :fee,
          organization:,
          subscription:,
          fixed_charge:,
          fee_type: :fixed_charge,
          units: 10,
          amount_cents: 10_000,
          properties: {
            "fixed_charges_from_datetime" => boundaries[:fixed_charges_from_datetime].iso8601(3),
            "fixed_charges_to_datetime" => boundaries[:fixed_charges_to_datetime].iso8601(3)
          }
        )
      end

      let(:fixed_charge_event) do
        create(
          :fixed_charge_event,
          subscription:,
          fixed_charge:,
          units: 15,
          timestamp: Time.zone.at(timestamp)
        )
      end

      before { existing_fee }

      it "creates a prorated fee for the delta units only" do
        # From March 20 to March 31 is 12 days (31 - 20 + 1)
        # Proration coefficient = 12/31 ≈ 0.387
        # Delta = 15 - 10 = 5 units
        # Amount = 5 * $10 * (12/31) ≈ $19.35
        expect(result).to be_success
        expect(result.fee).to be_present
        expect(result.fee.units).to eq(5)
        expect(result.fee.amount_cents).to eq(1935) # 5 * 1000 * (12/31) = 1935.48 rounded to 1935
      end

      it "computes the unit amounts from the prorated amount and the full delta" do
        # 5 units * 1000 * 12 / 31 = 1935.48387
        expect(result.fee.precise_amount_cents.round(5)).to eq(BigDecimal("1935.48387"))
        expect(result.fee.unit_amount_cents).to eq(387) # 1935 / 5
        expect(result.fee.precise_unit_amount.round(10)).to eq(BigDecimal("3.8709677419")) # 19.3548387097 / 5
      end
    end

    context "when units decrease (delta is negative)" do
      let(:timestamp) { Time.zone.parse("2024-03-20").to_i }
      let(:boundaries) do
        Subscriptions::DatesService.fixed_charge_pay_in_advance_interval(timestamp, subscription)
      end

      let(:existing_fee) do
        create(
          :fee,
          organization:,
          subscription:,
          fixed_charge:,
          fee_type: :fixed_charge,
          units: 10,
          amount_cents: 10_000,
          properties: {
            "fixed_charges_from_datetime" => boundaries[:fixed_charges_from_datetime].iso8601(3),
            "fixed_charges_to_datetime" => boundaries[:fixed_charges_to_datetime].iso8601(3)
          }
        )
      end

      let(:fixed_charge_event) do
        create(
          :fixed_charge_event,
          subscription:,
          fixed_charge:,
          units: 5,
          timestamp: Time.zone.at(timestamp)
        )
      end

      before { existing_fee }

      it "creates a zero-amount fee (no refund for prorated charges)" do
        expect(result).to be_success
        expect(result.fee).to be_present
        expect(result.fee.units).to eq(0)
        expect(result.fee.amount_cents).to eq(0)
      end
    end

    context "when there are multiple increases throughout the billing period" do
      let(:timestamp) { Time.zone.parse("2024-03-25").to_i }
      let(:boundaries) do
        Subscriptions::DatesService.fixed_charge_pay_in_advance_interval(timestamp, subscription)
      end

      let(:first_fee) do
        create(
          :fee,
          organization:,
          subscription:,
          fixed_charge:,
          fee_type: :fixed_charge,
          units: 5,
          amount_cents: 5_000, # First increase at beginning of period
          properties: {
            "fixed_charges_from_datetime" => boundaries[:fixed_charges_from_datetime].iso8601(3),
            "fixed_charges_to_datetime" => boundaries[:fixed_charges_to_datetime].iso8601(3)
          }
        )
      end

      let(:second_fee) do
        create(
          :fee,
          organization:,
          subscription:,
          fixed_charge:,
          fee_type: :fixed_charge,
          units: 5, # Second increase mid-period (5 -> 10 = delta of 5)
          amount_cents: 2_500, # Already prorated for some portion
          properties: {
            "fixed_charges_from_datetime" => boundaries[:fixed_charges_from_datetime].iso8601(3),
            "fixed_charges_to_datetime" => boundaries[:fixed_charges_to_datetime].iso8601(3)
          }
        )
      end

      let(:fixed_charge_event) do
        create(
          :fixed_charge_event,
          subscription:,
          fixed_charge:,
          units: 15,
          timestamp: Time.zone.at(timestamp)
        )
      end

      before do
        first_fee
        second_fee
      end

      it "calculates prorated delta from total already paid units" do
        # Already paid: 5 + 5 = 10 units
        # New units: 15, delta: 5
        # From March 25 to March 31 is 7 days (31 - 25 + 1)
        # Proration coefficient = 7/31 ≈ 0.226
        # Amount = 5 * $10 * (7/31) ≈ $11.29
        expect(result).to be_success
        expect(result.fee).to be_present
        expect(result.fee.units).to eq(5)
        expect(result.fee.amount_cents).to eq(1129) # 5 * 1000 * (7/31) = 1129.03 rounded to 1129
      end
    end

    context "with weekly plan interval" do
      let(:plan) { create(:plan, organization:, interval: "weekly", pay_in_advance: true) }
      let(:subscription) do
        create(
          :subscription,
          organization:,
          customer:,
          plan:,
          status: :active,
          started_at: Time.zone.parse("2024-03-04") # Monday
        )
      end
      let(:timestamp) { Time.zone.parse("2024-03-07").to_i } # Thursday

      let(:fixed_charge_event) do
        create(
          :fixed_charge_event,
          subscription:,
          fixed_charge:,
          units: 10,
          timestamp: Time.zone.at(timestamp)
        )
      end

      it "prorates correctly for weekly billing period" do
        # Week starts March 4 (Mon), ends March 10 (Sun) = 7 days
        # From March 7 (Thu) to March 10 (Sun) is 4 days
        # Proration coefficient = 4/7 ≈ 0.571
        # Amount = 10 * $10 * (4/7) ≈ $57.14
        expect(result).to be_success
        expect(result.fee).to be_present
        expect(result.fee.units).to eq(10)
        expect(result.fee.amount_cents).to eq(5714) # 10 * 1000 * (4/7) = 5714.29 rounded to 5714
      end
    end

    context "with yearly plan interval" do
      let(:plan) { create(:plan, organization:, interval: "yearly", pay_in_advance: true) }
      let(:subscription) do
        create(
          :subscription,
          organization:,
          customer:,
          plan:,
          status: :active,
          started_at: Time.zone.parse("2024-01-01")
        )
      end
      let(:timestamp) { Time.zone.parse("2024-07-01").to_i } # Mid-year

      let(:fixed_charge_event) do
        create(
          :fixed_charge_event,
          subscription:,
          fixed_charge:,
          units: 10,
          timestamp: Time.zone.at(timestamp)
        )
      end

      it "prorates correctly for yearly billing period" do
        # 2024 is a leap year with 366 days
        # From July 1 to Dec 31 is 184 days
        # Proration coefficient = 184/366 ≈ 0.503
        # Amount = 10 * $10 * (184/366) ≈ $50.27
        expect(result).to be_success
        expect(result.fee).to be_present
        expect(result.fee.units).to eq(10)
        expect(result.fee.amount_cents).to eq(5027) # 10 * 1000 * (184/366) = 5027.32 rounded to 5027
      end
    end
  end

  context "when units increase and previous fee belongs to parent fixed charge" do
    let(:parent_fixed_charge) do
      create(:fixed_charge, add_on:, units: 5, properties: {amount: "10"}, prorated: false, pay_in_advance: true)
    end

    let(:fixed_charge) do
      create(
        :fixed_charge,
        plan:,
        add_on:,
        units: 15,
        properties: {amount: "10"},
        prorated: false,
        pay_in_advance: true,
        parent: parent_fixed_charge
      )
    end

    let(:boundaries) {
      Subscriptions::DatesService.fixed_charge_pay_in_advance_interval(timestamp, subscription)
    }

    let(:existing_fee) do
      create(
        :fee,
        organization:,
        subscription:,
        fixed_charge: parent_fixed_charge,
        fee_type: :fixed_charge,
        units: 5,
        amount_cents: 5_000,
        properties: {
          "fixed_charges_from_datetime" => boundaries[:fixed_charges_from_datetime].iso8601(3),
          "fixed_charges_to_datetime" => boundaries[:fixed_charges_to_datetime].iso8601(3)
        }
      )
    end

    let(:fixed_charge_event) do
      create(
        :fixed_charge_event,
        subscription:,
        fixed_charge:,
        units: 15,
        timestamp: Time.zone.at(timestamp)
      )
    end

    before do
      existing_fee
    end

    it "creates a fee for only the delta units (15 - 5 = 10)" do
      expect(result).to be_success
      expect(result.fee).to be_present
      expect(result.fee.units).to eq(10) # 15 - 5 = 10 delta units
      expect(result.fee.amount_cents).to eq(10_000) # 10 units * $10 = $100
    end
  end

  context "when organization has the fixed_charge_usage_delta_migration feature flag enabled" do
    let_it_be(:organization) { create(:organization, feature_flags: ["fixed_charge_usage_delta_migration"]) }
    let_it_be(:add_on, refind: true) { create(:add_on, organization:) }
    let_it_be(:plan, refind: true) { create(:plan, organization:, interval: "monthly", pay_in_advance: true) }
    let(:billable_metric) { create(:sum_billable_metric, :recurring, organization:) }
    let(:usage_charge) do
      create(
        :standard_charge,
        plan:,
        billable_metric:,
        pay_in_advance: true,
        prorated: true,
        deleted_at: Time.current
      )
    end

    let(:boundaries) do
      Subscriptions::DatesService.fixed_charge_pay_in_advance_interval(timestamp, subscription)
    end

    let(:usage_fee) do
      create(
        :charge_fee,
        organization:,
        subscription:,
        charge: usage_charge,
        units: 3,
        properties: {
          "charges_from_datetime" => boundaries[:fixed_charges_from_datetime].iso8601(3),
          "charges_to_datetime" => boundaries[:fixed_charges_to_datetime].iso8601(3)
        }
      )
    end

    let(:fixed_charge_event) do
      create(
        :fixed_charge_event,
        subscription:,
        fixed_charge:,
        units: 4,
        timestamp: Time.zone.at(timestamp)
      )
    end

    before do
      usage_fee
    end

    it "counts the discarded usage charge units as already paid" do
      expect(result).to be_success
      expect(result.fee).to be_present
      expect(result.fee.units).to eq(1) # 4 - 3 = 1 delta unit
      expect(result.fee.amount_cents).to eq(1_000) # 1 unit * $10 = $10
    end

    context "when the fixed charge is prorated" do
      let(:timestamp) { Time.zone.parse("2024-03-20").to_i }
      let(:fixed_charge) do
        create(
          :fixed_charge,
          plan:,
          add_on:,
          units: 10,
          properties: {amount: "10"},
          prorated: true,
          pay_in_advance: true
        )
      end

      it "creates a prorated fee for the delta units only" do
        # From March 20 to March 31 is 12 days (31 - 20 + 1)
        # Delta = 4 - 3 = 1 unit
        # Amount = 1 * $10 * (12/31) ≈ $3.87
        expect(result).to be_success
        expect(result.fee.units).to eq(1)
        expect(result.fee.amount_cents).to eq(387) # 1 * 1000 * (12/31) = 387.09 rounded to 387
      end
    end

    context "when a fixed charge fee also exists for the period" do
      let(:existing_fee) do
        create(
          :fee,
          organization:,
          subscription:,
          fixed_charge:,
          fee_type: :fixed_charge,
          units: 1,
          amount_cents: 1_000,
          properties: {
            "fixed_charges_from_datetime" => boundaries[:fixed_charges_from_datetime].iso8601(3),
            "fixed_charges_to_datetime" => boundaries[:fixed_charges_to_datetime].iso8601(3)
          }
        )
      end

      let(:fixed_charge_event) do
        create(
          :fixed_charge_event,
          subscription:,
          fixed_charge:,
          units: 5,
          timestamp: Time.zone.at(timestamp)
        )
      end

      before do
        existing_fee
      end

      it "sums both fee types as already paid units" do
        expect(result).to be_success
        expect(result.fee.units).to eq(1) # 5 - (3 + 1) = 1 delta unit
        expect(result.fee.amount_cents).to eq(1_000)
      end
    end

    context "when units decrease below the usage charge units" do
      let(:fixed_charge_event) do
        create(
          :fixed_charge_event,
          subscription:,
          fixed_charge:,
          units: 2,
          timestamp: Time.zone.at(timestamp)
        )
      end

      it "creates a zero-amount fee" do
        expect(result).to be_success
        expect(result.fee.units).to eq(0)
        expect(result.fee.amount_cents).to eq(0)
      end
    end

    context "when the usage fee belongs to a previous billing period" do
      let(:usage_fee) do
        create(
          :charge_fee,
          organization:,
          subscription:,
          charge: usage_charge,
          units: 3,
          properties: {
            "charges_from_datetime" => (boundaries[:fixed_charges_from_datetime] - 1.month).iso8601(3),
            "charges_to_datetime" => (boundaries[:fixed_charges_to_datetime] - 1.month).iso8601(3)
          }
        )
      end

      it "does not count the usage charge units" do
        expect(result).to be_success
        expect(result.fee.units).to eq(4)
        expect(result.fee.amount_cents).to eq(4_000)
      end
    end

    context "when the usage charge is not discarded" do
      let(:usage_charge) do
        create(
          :standard_charge,
          plan:,
          billable_metric:,
          pay_in_advance: true,
          prorated: true
        )
      end

      it "does not count the usage charge units" do
        expect(result).to be_success
        expect(result.fee.units).to eq(4)
        expect(result.fee.amount_cents).to eq(4_000)
      end
    end
  end

  context "when organization does not have the fixed_charge_usage_delta_migration feature flag" do
    let(:billable_metric) { create(:sum_billable_metric, :recurring, organization:) }
    let(:usage_charge) do
      create(
        :standard_charge,
        plan:,
        billable_metric:,
        pay_in_advance: true,
        prorated: true,
        deleted_at: Time.current
      )
    end

    let(:boundaries) do
      Subscriptions::DatesService.fixed_charge_pay_in_advance_interval(timestamp, subscription)
    end

    let(:usage_fee) do
      create(
        :charge_fee,
        organization:,
        subscription:,
        charge: usage_charge,
        units: 3,
        properties: {
          "charges_from_datetime" => boundaries[:fixed_charges_from_datetime].iso8601(3),
          "charges_to_datetime" => boundaries[:fixed_charges_to_datetime].iso8601(3)
        }
      )
    end

    let(:fixed_charge_event) do
      create(
        :fixed_charge_event,
        subscription:,
        fixed_charge:,
        units: 4,
        timestamp: Time.zone.at(timestamp)
      )
    end

    before do
      usage_fee
    end

    it "does not count the usage charge units" do
      expect(result).to be_success
      expect(result.fee.units).to eq(4)
      expect(result.fee.amount_cents).to eq(4_000)
    end
  end

  context "when units increase outside the first month of a yearly period billing charges monthly" do
    let(:plan) do
      create(
        :plan,
        organization:,
        interval: "yearly",
        pay_in_advance: true,
        bill_charges_monthly: true,
        bill_fixed_charges_monthly: false
      )
    end
    let(:customer) { create(:customer, organization:, timezone: "UTC") }
    let(:subscription) do
      create(
        :subscription,
        :anniversary,
        organization:,
        customer:,
        plan:,
        status: :active,
        subscription_at: Time.zone.parse("2026-07-06"),
        started_at: Time.zone.parse("2026-07-06")
      )
    end
    let(:fixed_charge) do
      create(:fixed_charge, plan:, add_on:, units: 10, properties: {amount: "10"}, prorated: true, pay_in_advance: true)
    end
    let(:timestamp) { Time.zone.parse("2026-10-15").to_i }

    let(:existing_fee) do
      create(
        :fee,
        organization:,
        subscription:,
        fixed_charge:,
        fee_type: :fixed_charge,
        units: 10,
        amount_cents: 10_000,
        properties: {
          "fixed_charges_from_datetime" => "2026-07-06T00:00:00.000Z",
          "fixed_charges_to_datetime" => "2027-07-05T23:59:59.999Z"
        }
      )
    end

    let(:fixed_charge_event) do
      create(:fixed_charge_event, subscription:, fixed_charge:, units: 20, timestamp: Time.zone.at(timestamp))
    end

    before { existing_fee }

    it "bills the delta units prorated on the yearly fixed charge period" do
      # 264 days from 2026-10-15 to 2027-07-05 out of 365: 10 * 1000 * 264 / 365 = 7232.88
      expect(result).to be_success
      expect(result.fee.units).to eq(10)
      expect(result.fee.amount_cents).to eq(7233)
      expect(result.fee.properties["fixed_charges_from_datetime"]).to eq("2026-07-06T00:00:00.000Z")
      expect(result.fee.properties["fixed_charges_to_datetime"]).to eq("2027-07-05T23:59:59.999Z")
      expect(result.fee.properties["fixed_charges_duration"]).to eq(365)
    end

    context "when the customer timezone changed after the first fee of the period" do
      let(:customer) { create(:customer, organization:, timezone: "America/New_York") }

      it "deducts the units of the fee stored with the previous timezone" do
        expect(result).to be_success
        expect(result.fee.units).to eq(10)
        expect(result.fee.properties["fixed_charges_to_datetime"]).to eq("2027-07-05T03:59:59.999Z")
      end

      context "when units are added in the middle of the day" do
        let(:timestamp) { Time.find_zone("America/New_York").parse("2026-10-15 12:00").to_i }

        it "prorates the delta units in the new timezone" do
          # 263 days from 2026-10-15 to 2027-07-04 out of 365: 10 * 1000 * 263 / 365 = 7205.48
          expect(result).to be_success
          expect(result.fee.amount_cents).to eq(7205)
        end
      end
    end

    context "when a fee belongs to the previous fixed charge period" do
      let(:existing_fee) do
        create(
          :fee,
          organization:,
          subscription:,
          fixed_charge:,
          fee_type: :fixed_charge,
          units: 10,
          amount_cents: 10_000,
          properties: {
            "fixed_charges_from_datetime" => "2025-07-06T00:00:00.000Z",
            "fixed_charges_to_datetime" => "2026-07-05T23:59:59.999Z"
          }
        )
      end

      it "does not deduct its units" do
        expect(result).to be_success
        expect(result.fee.units).to eq(20)
      end
    end
  end
end
