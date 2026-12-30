# frozen_string_literal: true

require "rails_helper"

RSpec.describe Fees::SubscriptionService do
  subject(:fees_subscription_service) do
    described_class.new(
      invoice:,
      subscription:,
      boundaries:,
      context:
    )
  end

  let(:billing_entity) { create(:billing_entity) }
  let(:organization) { billing_entity.organization }
  let(:customer) { create(:customer, organization:) }
  let(:tax) { create(:tax, organization:, rate: 20) }
  let(:started_at) { Time.zone.parse("2022-01-01 00:01") }
  let(:created_at) { started_at }
  let(:subscription_at) { started_at }
  let(:context) { nil }

  let(:plan) do
    create(
      :plan,
      organization:,
      amount_cents: 100,
      amount_currency: "EUR"
    )
  end
  let(:invoice) { create(:invoice, organization:, customer:) }
  let(:boundaries) do
    BillingPeriodBoundaries.new(
      from_datetime: Time.zone.parse("2022-03-01 00:00:00"),
      to_datetime: Time.zone.parse("2022-03-31 23:59:59"),
      charges_from_datetime: Time.zone.parse("2022-03-01 00:00:00"),
      charges_to_datetime: Time.zone.parse("2022-03-31 23:59:59"),
      charges_duration: 31.days,
      timestamp: Time.zone.parse("2022-04-02 00:00").end_of_month.to_i
    )
  end

  let(:subscription) do
    create(
      :subscription,
      plan:,
      started_at:,
      subscription_at:,
      customer:,
      created_at:,
      external_id: "sub_id"
    )
  end

  before { tax }

  context "when invoice is on a full period" do
    it "creates a fee" do
      result = fees_subscription_service.call

      expect(result.fee).to have_attributes(
        id: String,
        organization_id: organization.id,
        billing_entity_id: billing_entity.id,
        invoice_id: invoice.id,
        amount_cents: 100,
        precise_amount_cents: 100.0,
        amount_currency: "EUR",
        units: 1,
        events_count: nil,
        payment_status: "pending",
        unit_amount_cents: 100,
        precise_unit_amount: 1,
        amount_details: {"plan_amount_cents" => 100}
      )
    end

    it "persists fee" do
      expect { fees_subscription_service.call }.to change(Fee, :count).by(1)
    end

    context "when the plan amount has no exact Float representation" do
      let(:plan) { create(:plan, organization:, amount_cents: 9032, amount_currency: "EUR") }

      it "stores the exact unit amount" do
        result = fees_subscription_service.call

        expect(result.fee.reload).to have_attributes(
          unit_amount_cents: 9032,
          precise_unit_amount: BigDecimal("90.32") # 9032 cents / 100
        )
      end
    end

    [7, 9032, 9033, 10_000].each do |cents|
      context "when the plan amount is #{cents} cents" do
        let(:plan) { create(:plan, organization:, amount_cents: cents, amount_currency: "EUR") }

        it "stores the plan amount divided by the subunit exactly" do
          result = fees_subscription_service.call

          expect(result.fee.reload.precise_unit_amount).to eq(BigDecimal(cents) / 100)
        end
      end
    end

    [["JPY", BigDecimal("9032")], ["KWD", BigDecimal("9.032")]].each do |currency, expected|
      context "when the plan currency is #{currency}" do
        let(:plan) { create(:plan, organization:, amount_cents: 9032, amount_currency: currency) }

        it "divides by the currency subunit" do
          result = fees_subscription_service.call

          expect(result.fee.reload.precise_unit_amount).to eq(expected) # 9032 / 1 for JPY, 9032 / 1000 for KWD
        end
      end
    end

    context "with preview context" do
      let(:context) { :preview }

      it "does not persist fee" do
        expect { fees_subscription_service.call }.not_to change(Fee, :count)
      end
    end

    context "when plan has a trial period" do
      before do
        plan.update(trial_period: trial_duration)
        subscription.update(started_at: boundaries.from_datetime)
      end

      context "when trial end in period" do
        let(:trial_duration) { 3 }

        it "creates a fee with prorated amount based on trial" do
          result = fees_subscription_service.call

          expect(result.fee).to have_attributes(
            id: String,
            amount_cents: 90,
            precise_amount_cents: 90.32258064516128,
            unit_amount_cents: 90,
            precise_unit_amount: 0.9,
            amount_details: {"plan_amount_cents" => 100}
          )
        end
      end

      context "when trial ends after end of period" do
        let(:trial_duration) { 45 }

        it "creates a fee with zero amount" do
          result = fees_subscription_service.call

          expect(result.fee).to have_attributes(
            amount_cents: 0,
            precise_amount_cents: 0.0
          )
        end
      end
    end

    context "when there is adjusted fee" do
      let(:adjusted_fee) do
        create(
          :adjusted_fee,
          invoice:,
          subscription:,
          properties:,
          adjusted_units: true,
          adjusted_amount: false,
          units: 3
        )
      end
      let(:properties) do
        {
          from_datetime: boundaries.from_datetime,
          to_datetime: boundaries.to_datetime
        }
      end

      before do
        adjusted_fee
        invoice.draft!
      end

      context "with adjusted units" do
        it "creates a fee" do
          result = fees_subscription_service.call

          expect(result.fee).to have_attributes(
            id: String,
            invoice_id: invoice.id,
            amount_cents: 300,
            precise_amount_cents: 300.0,
            amount_currency: "EUR",
            units: 3,
            events_count: nil,
            payment_status: "pending",
            unit_amount_cents: 100,
            precise_unit_amount: 1
          )
        end
      end

      context "with adjusted units on a plan amount with no exact Float representation" do
        let(:plan) { create(:plan, organization:, amount_cents: 9032, amount_currency: "EUR") }

        it "creates a fee with the exact unit amount" do
          result = fees_subscription_service.call

          expect(result.fee.reload).to have_attributes(
            amount_cents: 27_096, # 3 units * 9032 cents
            units: 3,
            unit_amount_cents: 9032,
            precise_unit_amount: BigDecimal("90.32") # 9032 cents / 100
          )
        end
      end

      context "with an adjusted unit amount" do
        let(:adjusted_fee) do
          create(
            :adjusted_fee,
            invoice:,
            subscription:,
            properties:,
            adjusted_units: false,
            adjusted_amount: true,
            units: 3,
            unit_amount_cents: 7,
            unit_precise_amount_cents: BigDecimal("7")
          )
        end

        it "keeps the exact adjusted unit amount" do
          result = fees_subscription_service.call

          expect(result.fee.reload).to have_attributes(
            amount_cents: 21, # 3 units * 7 cents
            units: 3,
            unit_amount_cents: 7,
            precise_unit_amount: BigDecimal("0.07") # 7 cents / 100
          )
        end
      end

      context "with adjusted amount" do
        let(:adjusted_fee) do
          create(
            :adjusted_fee,
            invoice:,
            subscription:,
            properties:,
            adjusted_units: false,
            adjusted_amount: true,
            units: 3,
            unit_amount_cents: 200,
            unit_precise_amount_cents: 200.0
          )
        end

        it "creates a fee" do
          result = fees_subscription_service.call

          expect(result.fee).to have_attributes(
            id: String,
            invoice_id: invoice.id,
            amount_cents: 600,
            precise_amount_cents: 600.0,
            amount_currency: "EUR",
            units: 3,
            events_count: nil,
            payment_status: "pending",
            unit_amount_cents: 200,
            precise_unit_amount: 2
          )
        end

        context "when precise unit amounts are used" do
          let(:adjusted_fee) do
            create(
              :adjusted_fee,
              invoice:,
              subscription:,
              properties:,
              adjusted_units: false,
              adjusted_amount: true,
              units: 1000,
              unit_amount_cents: 0,
              unit_precise_amount_cents: 0.1
            )
          end

          it "creates a fee" do
            result = fees_subscription_service.call

            expect(result.fee).to have_attributes(
              id: String,
              invoice_id: invoice.id,
              amount_cents: 100,
              precise_amount_cents: 100.0,
              amount_currency: "EUR",
              units: 1000,
              events_count: nil,
              payment_status: "pending",
              unit_amount_cents: 0,
              precise_unit_amount: 0.001
            )
          end
        end
      end

      context "with adjusted display name" do
        let(:adjusted_fee) do
          create(
            :adjusted_fee,
            invoice:,
            subscription:,
            properties:,
            adjusted_units: false,
            adjusted_amount: false,
            units: 1,
            invoice_display_name: "test123"
          )
        end

        it "creates a fee" do
          result = fees_subscription_service.call

          expect(result.fee).to have_attributes(
            id: String,
            invoice_id: invoice.id,
            amount_cents: 100,
            precise_amount_cents: 100.0,
            amount_currency: "EUR",
            units: 1,
            events_count: nil,
            payment_status: "pending",
            unit_amount_cents: 100,
            precise_unit_amount: 1,
            invoice_display_name: "test123"
          )
        end
      end

      context "with invoice NOT in draft status" do
        before { invoice.finalized! }

        it "creates a fee without using adjusted fee attributes" do
          result = fees_subscription_service.call

          expect(result.fee).to have_attributes(
            id: String,
            invoice_id: invoice.id,
            amount_cents: 100,
            precise_amount_cents: 100.0,
            amount_currency: "EUR",
            units: 1,
            events_count: nil,
            payment_status: "pending",
            unit_amount_cents: 100,
            precise_unit_amount: 1
          )
        end
      end
    end
  end

  context "when subscription has never been billed" do
    let(:boundaries) do
      BillingPeriodBoundaries.new(
        from_datetime: subscription.started_at.beginning_of_day,
        to_datetime: subscription.started_at.end_of_month.end_of_day,
        timestamp: (subscription.started_at.end_of_month + 1.day).to_i,
        charges_from_datetime: subscription.started_at.beginning_of_day,
        charges_to_datetime: subscription.started_at.end_of_month.end_of_day,
        charges_duration: 30.days
      )
    end

    context "when plan is weekly" do
      let(:boundaries) do
        BillingPeriodBoundaries.new(
          from_datetime: subscription.started_at.to_date.beginning_of_day,
          to_datetime: subscription.started_at.end_of_week.end_of_day,
          charges_from_datetime: subscription.started_at.to_date.beginning_of_day,
          charges_to_datetime: subscription.started_at.end_of_week.end_of_day,
          charges_duration: 30.days,
          timestamp: (subscription.started_at.end_of_week + 1.day).to_i
        )
      end

      before do
        plan.weekly!
      end

      context "when subscription start is on Monday" do
        let(:started_at) { Time.zone.parse("2022-06-20 00:01") }

        it "creates a fee" do
          result = fees_subscription_service.call

          expect(result.fee).to have_attributes(
            id: String,
            invoice_id: invoice.id,
            amount_cents: 100,
            precise_amount_cents: 100.0,
            amount_currency: "EUR",
            unit_amount_cents: 100,
            precise_unit_amount: 1,
            units: 1
          )
        end

        context "when plan has a trial period" do
          before { plan.update(trial_period: trial_duration) }

          context "when trial end during period" do
            let(:trial_duration) { 3 }

            it "creates a fee with prorated amount based on trial" do
              result = fees_subscription_service.call

              # 100 - ((100/7)*3)
              expect(result.fee).to have_attributes(
                amount_cents: 57,
                precise_amount_cents: 57.14285714285714
              )
            end
          end

          context "when trial end after end of period" do
            let(:trial_duration) { 10 }

            it "creates a fee with zero amount" do
              result = fees_subscription_service.call

              expect(result.fee).to have_attributes(
                amount_cents: 0,
                precise_amount_cents: 0.0
              )
            end
          end
        end

        context "when plan is pay in advance" do
          before { plan.update(pay_in_advance: true) }

          it "creates a fee" do
            result = fees_subscription_service.call

            expect(result.fee).to have_attributes(
              amount_cents: 100,
              precise_amount_cents: 100.0
            )
          end

          context "when plan has a trial period" do
            before { plan.update(trial_period: trial_duration) }

            context "when trial end in period" do
              let(:trial_duration) { 3 }

              it "creates a fee with prorated amount based on trial" do
                result = fees_subscription_service.call

                expect(result.fee).to have_attributes(
                  amount_cents: 57,
                  precise_amount_cents: 57.14285714285714
                )
              end
            end

            context "when trial end after period" do
              let(:trial_duration) { 10 }

              it "creates a fee with zero amount" do
                result = fees_subscription_service.call

                expect(result.fee).to have_attributes(
                  amount_cents: 0,
                  precise_amount_cents: 0.0
                )
              end
            end
          end
        end
      end

      context "when subscription start is on any other day" do
        let(:started_at) { Time.zone.parse("2022-06-22 00:00") }

        it "creates a fee" do
          result = fees_subscription_service.call

          expect(result.fee).to have_attributes(
            id: String,
            invoice_id: invoice.id,
            amount_cents: 71,
            precise_amount_cents: 71.42857142857143,
            amount_currency: plan.amount_currency,
            units: 1
          )
        end

        context "when plan has a trial period" do
          before { plan.update(trial_period: trial_duration) }

          context "when trial end during the period" do
            let(:trial_duration) { 3 }

            it "creates a fee with prorated amount based on trial" do
              result = fees_subscription_service.call

              expect(result.fee).to have_attributes(
                amount_cents: 29,
                precise_amount_cents: 28.57142857142857
              )
            end
          end

          context "when trial end after the period end" do
            let(:trial_duration) { 10 }

            it "creates a fee with zero amount" do
              result = fees_subscription_service.call

              expect(result.fee).to have_attributes(
                amount_cents: 0,
                precise_amount_cents: 0.0
              )
            end
          end
        end

        context "when plan is pay in advance" do
          before { plan.update(pay_in_advance: true) }

          it "creates a fee" do
            result = fees_subscription_service.call

            expect(result.fee).to have_attributes(
              amount_cents: 71,
              precise_amount_cents: 71.42857142857143
            )
          end

          context "when plan has a trial period" do
            before { plan.update(trial_period: trial_duration) }

            context "when trial end during the period" do
              let(:trial_duration) { 3 }

              it "creates a fee with prorated amount based on trial" do
                result = fees_subscription_service.call

                expect(result.fee).to have_attributes(
                  amount_cents: 29,
                  precise_amount_cents: 28.57142857142857
                )
              end
            end

            context "when trial end after the period end" do
              let(:trial_duration) { 10 }

              it "creates a fee with zero amount" do
                result = fees_subscription_service.call

                expect(result.fee).to have_attributes(
                  amount_cents: 0,
                  precise_amount_cents: 0.0
                )
              end
            end
          end
        end

        context "when subscription is created in the past" do
          context "when plan is pay in advance" do
            let(:created_at) { subscription_at + 2.days }

            before { plan.update(pay_in_advance: true) }

            it "creates a full amount fee" do
              result = fees_subscription_service.call

              expect(result.fee).to have_attributes(
                amount_cents: result.fee.amount_cents,
                precise_amount_cents: result.fee.amount_cents
              )
            end
          end

          context "when subscription has started before previous billing period" do
            let(:created_at) { subscription_at + 8.days }

            let(:boundaries) do
              BillingPeriodBoundaries.new(
                from_datetime: subscription.created_at.beginning_of_week.beginning_of_day,
                to_datetime: subscription.created_at.end_of_week.end_of_day,
                timestamp: (subscription.created_at.end_of_week + 1.day).to_i,
                charges_from_datetime: subscription.started_at.beginning_of_day,
                charges_to_datetime: subscription.started_at.end_of_month.end_of_day,
                charges_duration: 30.days
              )
            end

            it "creates a full amount fee" do
              result = fees_subscription_service.call

              expect(result.fee).to have_attributes(
                amount_cents: result.fee.amount_cents,
                precise_amount_cents: result.fee.amount_cents
              )
            end
          end
        end
      end
    end

    context "when plan is monthly" do
      before { plan.monthly! }

      context "when subscription start is on the 1st of the month" do
        let(:started_at) { Time.zone.parse("2022-01-01 00:01") }

        it "creates a fee" do
          result = fees_subscription_service.call

          expect(result.fee).to have_attributes(
            id: String,
            invoice_id: invoice.id,
            amount_cents: 100,
            precise_amount_cents: 100.0,
            amount_currency: "EUR",
            unit_amount_cents: 100,
            precise_unit_amount: 1,
            units: 1
          )
        end

        context "when plan has a trial period" do
          before { plan.update(trial_period: trial_duration) }

          context "when trial end during period" do
            let(:trial_duration) { 3 }

            it "creates a fee with prorated amount based on trial" do
              result = fees_subscription_service.call

              expect(result.fee).to have_attributes(
                amount_cents: 90,
                precise_amount_cents: 90.32258064516128
              )
            end
          end

          context "when trial end after end of period" do
            let(:trial_duration) { 45 }

            it "creates a fee with zero amount" do
              result = fees_subscription_service.call

              expect(result.fee).to have_attributes(
                amount_cents: 0,
                precise_amount_cents: 0.0
              )
            end
          end
        end

        context "when plan is pay in advance" do
          let(:boundaries) do
            BillingPeriodBoundaries.new(
              from_datetime: subscription.started_at.to_date.beginning_of_day,
              to_datetime: subscription.started_at.end_of_month.end_of_day,
              charges_from_datetime: subscription.started_at.to_date.beginning_of_day,
              charges_to_datetime: subscription.started_at.end_of_month.end_of_day,
              charges_duration: 30.days,
              timestamp: (subscription.started_at + 1.day).to_i
            )
          end

          before { plan.update(pay_in_advance: true) }

          it "creates a fee" do
            result = fees_subscription_service.call

            expect(result.fee).to have_attributes(
              amount_cents: 100,
              precise_amount_cents: 100.0
            )
          end

          context "when plan has a trial period" do
            before { plan.update(trial_period: trial_duration) }

            context "when trial end in period" do
              let(:trial_duration) { 3 }

              it "creates a fee with prorated amount based on trial" do
                result = fees_subscription_service.call

                expect(result.fee).to have_attributes(
                  amount_cents: 90,
                  precise_amount_cents: 90.32258064516128
                )
              end
            end

            context "when trial end after period" do
              let(:trial_duration) { 45 }

              it "creates a fee with zero amount" do
                result = fees_subscription_service.call

                expect(result.fee).to have_attributes(
                  amount_cents: 0,
                  precise_amount_cents: 0.0
                )
              end
            end
          end
        end
      end

      context "when subscription start is on any other day" do
        let(:started_at) { Time.zone.parse("2022-03-15 00:00:00") }

        it "creates a fee" do
          result = fees_subscription_service.call

          expect(result.fee).to have_attributes(
            id: String,
            invoice_id: invoice.id,
            amount_cents: 55,
            precise_amount_cents: 54.83870967741935,
            amount_currency: plan.amount_currency,
            units: 1
          )
        end

        context "when plan has a trial period" do
          before { plan.update(trial_period: trial_duration) }

          context "when trial end during the period" do
            let(:trial_duration) { 3 }

            it "creates a fee with prorated amount based on trial" do
              result = fees_subscription_service.call

              expect(result.fee).to have_attributes(
                amount_cents: 45,
                precise_amount_cents: 45.16129032258064
              )
            end
          end

          context "when trial end after the period end" do
            let(:trial_duration) { 45 }

            it "creates a fee with zero amount" do
              result = fees_subscription_service.call

              expect(result.fee).to have_attributes(
                amount_cents: 0,
                precise_amount_cents: 0.0
              )
            end
          end
        end

        context "when plan is pay in advance" do
          let(:boundaries) do
            BillingPeriodBoundaries.new(
              from_datetime: subscription.started_at.to_date.beginning_of_day,
              to_datetime: subscription.started_at.end_of_month.end_of_day,
              charges_from_datetime: subscription.started_at.to_date.beginning_of_day,
              charges_to_datetime: subscription.started_at.end_of_month.end_of_day,
              charges_duration: 30.days,
              timestamp: (subscription.started_at + 1.day).to_i
            )
          end

          before { plan.update(pay_in_advance: true) }

          it "creates a fee" do
            result = fees_subscription_service.call

            expect(result.fee).to have_attributes(
              amount_cents: 55,
              precise_amount_cents: 54.83870967741935
            )
          end

          context "when plan has a trial period" do
            before { plan.update(trial_period: trial_duration) }

            context "when trial end during the period" do
              let(:trial_duration) { 3 }

              it "creates a fee with prorated amount based on trial" do
                result = fees_subscription_service.call

                expect(result.fee).to have_attributes(
                  amount_cents: 45,
                  precise_amount_cents: 45.16129032258064
                )
              end
            end

            context "when trial end after the period end" do
              let(:trial_duration) { 45 }

              it "creates a fee with zero amount" do
                result = fees_subscription_service.call

                expect(result.fee).to have_attributes(
                  amount_cents: 0,
                  precise_amount_cents: 0.0
                )
              end
            end
          end
        end
      end

      context "when subscription is based on anniversary date" do
        let(:started_at) { Time.zone.parse("2022-08-31 00:01") }

        let(:plan) do
          create(
            :plan,
            amount_cents: 3000,
            amount_currency: "EUR"
          )
        end

        let(:subscription) do
          create(
            :subscription,
            plan:,
            started_at:,
            subscription_at: DateTime.parse("2022-08-31"),
            billing_time: :anniversary,
            customer:,
            external_id: "sub_id"
          )
        end

        let(:boundaries) do
          BillingPeriodBoundaries.new(
            from_datetime: Time.zone.parse("2022-08-31 00:00:00"),
            to_datetime: Time.zone.parse("2022-09-30 23:59:59"),
            charges_from_datetime: Time.zone.parse("2022-08-30 22:00:00"),
            charges_to_datetime: Time.zone.parse("2022-09-30 21:59:59"),
            charges_duration: 30.days,
            timestamp: Time.zone.parse("2022-10-01 00:00").to_i
          )
        end

        context "when subscription is pay in advance" do
          before { plan.update(pay_in_advance: true) }

          context "when plan has a trial period" do
            before { plan.update(trial_period: 15) }

            it "creates a fee with prorated amount based on trial" do
              result = fees_subscription_service.call

              expect(result.fee).to have_attributes(
                amount_cents: 1600,
                precise_amount_cents: 1600.0
              )
            end

            context "with customer timezone" do
              let(:customer) { create(:customer, organization:, timezone: "Europe/Paris") }

              let(:boundaries) do
                BillingPeriodBoundaries.new(
                  from_datetime: Time.zone.parse("2022-08-30 22:00:00"),
                  to_datetime: Time.zone.parse("2022-09-30 21:59:59"),
                  charges_from_datetime: Time.zone.parse("2022-08-30 22:00:00"),
                  charges_to_datetime: Time.zone.parse("2022-09-30 21:59:59"),
                  charges_duration: 30.days,
                  timestamp: Time.zone.parse("2022-10-01 00:00").to_i
                )
              end

              it "creates a fee with prorated amount based on trial" do
                result = fees_subscription_service.call

                expect(result.fee).to have_attributes(
                  amount_cents: 1600,
                  precise_amount_cents: 1600.0
                )
              end
            end
          end
        end
      end

      context "when the prorated amount lands on half a cent" do
        let(:started_at) { Time.zone.parse("2022-04-16 00:00:00") }
        let(:plan) { create(:plan, organization:, amount_cents: 101, amount_currency: "EUR") }

        it "rounds the amount up and derives the unit amounts from the rounded cents" do
          result = fees_subscription_service.call

          expect(result.fee).to have_attributes(
            amount_cents: 51, # 101 * 15 / 30 = 50.5, April 16 to April 30 is 15 days out of 30
            precise_amount_cents: 50.5,
            unit_amount_cents: 51,
            precise_unit_amount: BigDecimal("0.51") # 51 / 100, not 0.505
          )
        end
      end

      context "when the trial ends on the UTC day of the period end, for a customer behind UTC" do
        let(:customer) { create(:customer, organization:, timezone: "America/New_York") }
        let(:plan) { create(:plan, organization:, amount_cents: 3100, amount_currency: "EUR", trial_period: 30) }

        # January 2022 in New York ends on 2022-02-01 at 04:59:59 UTC
        let(:boundaries) do
          BillingPeriodBoundaries.new(
            from_datetime: started_at.in_time_zone("America/New_York").beginning_of_day.utc,
            to_datetime: Time.zone.parse("2022-02-01 04:59:59.999"),
            charges_from_datetime: started_at,
            charges_to_datetime: Time.zone.parse("2022-02-01 04:59:59.999"),
            charges_duration: 31,
            timestamp: Time.zone.parse("2022-02-01 12:00:00").to_i
          )
        end

        context "when the trial ends before the period end" do
          let(:started_at) { Time.zone.parse("2022-01-02 02:00:00") }

          it "bills the last day of the period" do
            result = fees_subscription_service.call

            # The trial ends on 2022-02-01 at 02:00 UTC, January 31 at 21:00 in New York
            expect(result.fee).to have_attributes(
              amount_cents: 100, # 1 day * 3100 / 31
              precise_amount_cents: 100.0,
              unit_amount_cents: 100
            )
          end
        end

        context "when the trial ends after the period end" do
          let(:started_at) { Time.zone.parse("2022-01-02 15:00:00") }

          it "creates a fee with zero amount" do
            result = fees_subscription_service.call

            # The trial ends on 2022-02-01 at 15:00 UTC, February 1 at 10:00 in New York.
            # Its UTC date starts before the period end, so the zero comes from the day count: -10 hours is 0 day.
            expect(result.fee).to have_attributes(
              amount_cents: 0,
              precise_amount_cents: 0.0,
              unit_amount_cents: 0
            )
          end
        end
      end

      context "when the clocks change during the period, for a customer behind UTC" do
        let(:customer) { create(:customer, organization:, timezone: "America/New_York") }
        let(:plan) { create(:plan, organization:, amount_cents: 3000, amount_currency: "EUR") }
        let(:started_at) { Time.zone.parse("2022-11-01 04:00:00") }

        # November 2022 in New York starts at 04:00 UTC (UTC-4) and ends on 2022-12-01 at 04:59:59 UTC (UTC-5)
        let(:boundaries) do
          BillingPeriodBoundaries.new(
            from_datetime: started_at,
            to_datetime: Time.zone.parse("2022-12-01 04:59:59.999"),
            charges_from_datetime: started_at,
            charges_to_datetime: Time.zone.parse("2022-12-01 04:59:59.999"),
            charges_duration: 30,
            timestamp: Time.zone.parse("2022-12-01 12:00:00").to_i
          )
        end

        it "counts the days in the customer timezone" do
          result = fees_subscription_service.call

          expect(result.fee).to have_attributes(
            amount_cents: 3000, # 30 days in New York * 3000 / 30, the same period covers 31 days in UTC
            precise_amount_cents: 3000.0,
            unit_amount_cents: 3000
          )
        end
      end
    end

    context "when plan is yearly" do
      before { plan.yearly! }

      context "when subscription start is on the 1st day of the year" do
        let(:started_at) { Time.zone.now.beginning_of_year }

        let(:boundaries) do
          BillingPeriodBoundaries.new(
            from_datetime: subscription.started_at.beginning_of_year.beginning_of_day,
            to_datetime: subscription.started_at.end_of_year.end_of_day,
            charges_from_datetime: subscription.started_at.beginning_of_day,
            charges_to_datetime: subscription.started_at.end_of_year.end_of_day,
            charges_duration: 30.days,
            timestamp: (subscription.started_at.end_of_year + 1.day).to_i
          )
        end

        it "creates a fee" do
          result = fees_subscription_service.call

          expect(result.fee).to have_attributes(
            id: String,
            invoice_id: invoice.id,
            amount_cents: 100,
            precise_amount_cents: 100,
            amount_currency: "EUR",
            unit_amount_cents: 100,
            precise_unit_amount: 1,
            units: 1
          )
        end

        context "when plan is pay in advance" do
          let(:boundaries) do
            BillingPeriodBoundaries.new(
              from_datetime: subscription.started_at.beginning_of_year.beginning_of_day,
              to_datetime: subscription.started_at.end_of_year.end_of_day,
              charges_from_datetime: subscription.started_at.beginning_of_day,
              charges_to_datetime: subscription.started_at.end_of_year.end_of_day,
              charges_duration: 30.days,
              timestamp: subscription.started_at.beginning_of_year.beginning_of_day.to_i
            )
          end

          before { plan.update(pay_in_advance: true) }

          it "creates a fee" do
            result = fees_subscription_service.call

            expect(result.fee).to have_attributes(
              amount_cents: plan.amount_cents,
              precise_amount_cents: plan.amount_cents
            )
          end
        end
      end

      context "when subscription start is on any other day" do
        let(:started_at) { Time.zone.parse("2022-03-15 00:00:00") }

        let(:boundaries) do
          BillingPeriodBoundaries.new(
            from_datetime: subscription.started_at.beginning_of_day,
            to_datetime: subscription.started_at.end_of_year.end_of_day,
            charges_from_datetime: subscription.started_at.beginning_of_day,
            charges_to_datetime: subscription.started_at.end_of_year.end_of_day,
            charges_duration: 30.days,
            timestamp: (subscription.started_at.end_of_year + 1.day).to_i
          )
        end

        it "creates a fee" do
          result = fees_subscription_service.call

          expect(result.fee).to have_attributes(
            id: String,
            invoice_id: invoice.id,
            amount_cents: 80,
            precise_amount_cents: 80,
            amount_currency: plan.amount_currency,
            units: 1
          )
        end

        context "when plan is pay in advance" do
          before { plan.update(pay_in_advance: true) }

          it "creates a fee" do
            result = fees_subscription_service.call

            expect(result.fee).to have_attributes(
              amount_cents: 80,
              precise_amount_cents: 80.0
            )
          end
        end
      end
    end
  end

  context "when subscription has already been billed once on an other period" do
    let(:started_at) { Time.zone.parse("2022-01-01 00:00") }

    let(:boundaries) do
      BillingPeriodBoundaries.new(
        from_datetime: subscription.started_at.beginning_of_day,
        to_datetime: subscription.started_at.end_of_month.end_of_day,
        timestamp: (subscription.started_at.end_of_month + 1.day).to_i,
        charges_from_datetime: subscription.started_at.beginning_of_day,
        charges_to_datetime: subscription.started_at.end_of_month.end_of_day,
        charges_duration: 30.days
      )
    end

    let(:invoice) do
      create(
        :invoice,
        issuing_date: subscription.started_at.end_of_month.to_date + 1.day
      )
    end

    before do
      other_invoice = create(:invoice, organization: customer.organization)
      create(:fee, subscription:, invoice: other_invoice)
    end

    it "creates a fee with full period amount" do
      result = fees_subscription_service.call

      expect(result.fee).to have_attributes(
        amount_cents: 100,
        precise_amount_cents: 100.0
      )
    end

    context "when plan has trial period" do
      context "when trial end during period" do
        before { plan.update(trial_period: 3) }

        it "creates a fee with prorated amount on trial period" do
          result = fees_subscription_service.call

          expect(result.fee).to have_attributes(
            amount_cents: 90,
            precise_amount_cents: 90.32258064516128
          )
        end

        context "when plan is pay in advance" do
          before do
            plan.update!(
              pay_in_advance: true,
              trial_period:,
              interval:
            )
          end

          context "when plan is weekly" do
            let(:boundaries) do
              BillingPeriodBoundaries.new(
                from_datetime: subscription.started_at.to_date.end_of_week.beginning_of_day,
                to_datetime: (subscription.started_at.end_of_week + 1.week).end_of_day,
                timestamp: (subscription.started_at.end_of_week + 1.day).to_i,
                charges_from_datetime: subscription.started_at.beginning_of_day,
                charges_to_datetime: subscription.started_at.end_of_month.end_of_day,
                charges_duration: 30.days
              )
            end

            let(:interval) { :weekly }
            let(:trial_period) { 5 }

            it "creates a fee with prorated amount on trial period" do
              result = fees_subscription_service.call

              expect(result.fee).to have_attributes(
                amount_cents: 57,
                precise_amount_cents: 57.14285714285714
              )
            end
          end

          context "when plan is monthly" do
            let(:interval) { :monthly }
            let(:trial_period) { 15 }

            let(:boundaries) do
              BillingPeriodBoundaries.new(
                from_datetime: subscription.started_at.beginning_of_day,
                to_datetime: subscription.started_at.end_of_month.end_of_day,
                timestamp: (subscription.started_at + 1.day).to_i,
                charges_from_datetime: subscription.started_at.beginning_of_day,
                charges_to_datetime: subscription.started_at.end_of_month.end_of_day,
                charges_duration: 30.days
              )
            end

            it "creates a fee with prorated amount on trial period" do
              result = fees_subscription_service.call

              expect(result.fee).to have_attributes(
                amount_cents: 52,
                precise_amount_cents: 51.61290322580645
              )
            end
          end

          context "when plan is yearly" do
            let(:boundaries) do
              BillingPeriodBoundaries.new(
                from_datetime: subscription.started_at.beginning_of_year.beginning_of_day,
                to_datetime: subscription.started_at.end_of_year.end_of_day,
                timestamp: (subscription.started_at.beginning_of_year + 1.day).to_i,
                charges_from_datetime: subscription.started_at.beginning_of_day,
                charges_to_datetime: subscription.started_at.end_of_month.end_of_day,
                charges_duration: 30.days
              )
            end

            let(:interval) { :yearly }
            let(:trial_period) { 35 }

            it "creates a fee with prorated amount on trial period" do
              result = fees_subscription_service.call

              expect(result.fee).to have_attributes(
                amount_cents: 90,
                precise_amount_cents: 90.41095890410958
              )
            end
          end
        end
      end

      context "when trial end after period" do
        before { plan.update(trial_period: 45) }

        it "creates a fee with 0 amount" do
          result = fees_subscription_service.call

          expect(result.fee).to have_attributes(
            amount_cents: 0,
            precise_amount_cents: 0.0
          )
        end
      end
    end
  end

  context "when already billed fee" do
    let(:plan) do
      create(
        :plan,
        amount_cents: 100,
        amount_currency: "EUR"
      )
    end

    let(:started_at) { Time.zone.parse("2022-01-01 00:00:00") }

    let(:boundaries) do
      BillingPeriodBoundaries.new(
        from_datetime: (subscription.started_at + 1.month).beginning_of_day,
        to_datetime: (subscription.started_at + 2.months).end_of_day,
        timestamp: (subscription.started_at + 2.months + 1.day).to_i,
        charges_from_datetime: subscription.started_at.beginning_of_day,
        charges_to_datetime: subscription.started_at.end_of_month.end_of_day,
        charges_duration: 30.days
      )
    end

    before do
      create(:fee, subscription:, invoice:)
    end

    it "does not create a fee" do
      expect { fees_subscription_service.call }.not_to change(Fee, :count)
    end
  end

  context "when billing a newly terminated subscription" do
    let(:started_at) { Time.zone.parse("2022-03-15 00:00:00") }

    let(:subscription) do
      create(
        :subscription,
        plan:,
        status: :terminated,
        started_at:,
        subscription_at:,
        customer:,
        external_id: "sub_id"
      )
    end

    let(:boundaries) do
      BillingPeriodBoundaries.new(
        from_datetime: subscription.started_at.beginning_of_month.beginning_of_day,
        to_datetime: (subscription.started_at + 5.days).end_of_day,
        timestamp: (subscription.started_at + 6.days).to_i,
        charges_from_datetime: subscription.started_at.beginning_of_day,
        charges_to_datetime: subscription.started_at.end_of_month.end_of_day,
        charges_duration: 30.days
      )
    end

    before do
      plan.update!(pay_in_advance: false)
    end

    it "creates a fee" do
      result = fees_subscription_service.call

      expect(result.fee).to have_attributes(
        id: String,
        invoice_id: invoice.id,
        amount_cents: 65,
        precise_amount_cents: 64.51612903225806,
        amount_currency: plan.amount_currency,
        units: 1
      )
    end

    context "with customer timezone" do
      let(:customer) { create(:customer, organization:, timezone: "Europe/Paris") }
      let(:from_datetime) do
        subscription.started_at.to_date.beginning_of_month.in_time_zone(customer.applicable_timezone).utc
      end
      let(:to_datetime) do
        (subscription.started_at + 5.days).to_date.in_time_zone(customer.applicable_timezone).end_of_day.utc
      end
      let(:boundaries) do
        BillingPeriodBoundaries.new(
          from_datetime:,
          to_datetime:,
          timestamp: (subscription.started_at + 6.days).to_i,
          charges_from_datetime: subscription.started_at.beginning_of_day,
          charges_to_datetime: subscription.started_at.end_of_month.end_of_day,
          charges_duration: 30.days
        )
      end

      it "creates a fee" do
        result = fees_subscription_service.call

        expect(result.fee).to have_attributes(
          id: String,
          invoice_id: invoice.id,
          amount_cents: 65,
          precise_amount_cents: 64.51612903225806,
          amount_currency: plan.amount_currency,
          units: 1
        )
      end
    end

    context "when plan is weekly" do
      let(:boundaries) do
        BillingPeriodBoundaries.new(
          from_datetime: subscription.started_at.beginning_of_week.beginning_of_day,
          to_datetime: (subscription.started_at + 1.day).end_of_day,
          timestamp: (subscription.started_at + 2.days).to_i,
          charges_from_datetime: subscription.started_at.beginning_of_day,
          charges_to_datetime: subscription.started_at.end_of_month.end_of_day,
          charges_duration: 30.days
        )
      end

      before do
        plan.weekly!
      end

      it "creates a fee" do
        result = fees_subscription_service.call

        expect(result.fee).to have_attributes(
          id: String,
          invoice_id: invoice.id,
          amount_cents: 43,
          precise_amount_cents: 42.85714285714286,
          amount_currency: plan.amount_currency,
          units: 1
        )
      end
    end

    context "with a next subscription" do
      before do
        create(:subscription, previous_subscription: subscription)
      end

      it "creates a fee" do
        result = fees_subscription_service.call

        expect(result.fee).to have_attributes(
          id: String,
          invoice_id: invoice.id,
          amount_cents: 61, # 100/31 * 19
          precise_amount_cents: 61.29032258064516, # 100/31 * 19
          amount_currency: plan.amount_currency,
          units: 1
        )
      end
    end

    context "when plan has trial period" do
      before do
        plan.update(trial_period: trial_duration)
        create(:subscription, previous_subscription: subscription)
      end

      context "when trial end before termination date" do
        let(:trial_duration) { 3 }

        it "creates a fee with prorated amount based on trial period" do
          result = fees_subscription_service.call

          expect(result.fee).to have_attributes(
            amount_cents: 6, # 2 days * (100 / 31)
            precise_amount_cents: 6.451612903225806 # 2 days * (100 / 31)
          )
        end
      end

      context "when trial end after termination date" do
        let(:trial_duration) { 45 }

        it "creates a fee with zero amount" do
          result = fees_subscription_service.call

          expect(result.fee).to have_attributes(
            amount_cents: 0,
            precise_amount_cents: 0.0
          )
        end
      end
    end
  end

  context "when billing a new upgraded subscription" do
    let(:previous_plan) { create(:plan, pay_in_advance: true, amount_cents: 80) }
    let(:previous_subscription) do
      create(
        :subscription,
        status: :terminated,
        plan: previous_plan,
        started_at: started_at - 6.months,
        customer:,
        external_id: "sub_id"
      )
    end
    let(:started_at) { Time.zone.parse("2022-03-15 00:00:00") }

    let(:subscription) do
      create(
        :subscription,
        plan:,
        started_at:,
        subscription_at:,
        previous_subscription:,
        customer:,
        external_id: "sub_id"
      )
    end

    let(:boundaries) do
      BillingPeriodBoundaries.new(
        from_datetime: subscription.started_at.beginning_of_day,
        to_datetime: subscription.started_at.end_of_month.end_of_day,
        timestamp: (subscription.started_at.end_of_month + 1.day).to_i,
        charges_from_datetime: subscription.started_at.beginning_of_day,
        charges_to_datetime: subscription.started_at.end_of_month.end_of_day,
        charges_duration: 30.days
      )
    end

    before { previous_plan.update!(pay_in_advance: false) }

    it "creates a subscription fee" do
      result = fees_subscription_service.call

      expect(result.fee).to have_attributes(
        id: String,
        invoice_id: invoice.id,
        amount_cents: 55,
        precise_amount_cents: 54.83870967741935,
        amount_currency: plan.amount_currency,
        units: 1
      )
    end

    context "with customer timezone" do
      let(:customer) { create(:customer, organization:, timezone: "Europe/Paris") }
      let(:from_datetime) do
        subscription.started_at.in_time_zone(customer.applicable_timezone).beginning_of_day.utc
      end
      let(:to_datetime) do
        subscription.started_at.end_of_month.to_date.in_time_zone(customer.applicable_timezone).end_of_day.utc
      end

      let(:boundaries) do
        BillingPeriodBoundaries.new(
          from_datetime:,
          to_datetime:,
          timestamp: (subscription.started_at + 17.days).to_i,
          charges_from_datetime: subscription.started_at.beginning_of_day,
          charges_to_datetime: subscription.started_at.end_of_month.end_of_day,
          charges_duration: 30.days
        )
      end

      it "creates a subscription fee" do
        result = fees_subscription_service.call

        expect(result.fee).to have_attributes(
          id: String,
          invoice_id: invoice.id,
          amount_cents: 55,
          precise_amount_cents: 54.83870967741935,
          amount_currency: plan.amount_currency,
          units: 1
        )
      end
    end

    context "when plan has trial period" do
      before { plan.update(trial_period: trial_duration) }

      context "when trial period end before period end" do
        let(:trial_duration) { (subscription.started_at.to_date - previous_subscription.started_at.to_date).to_i + 3 }

        it "creates a fee with prorated amount based on the trial" do
          result = fees_subscription_service.call

          expect(result.fee).to have_attributes(
            amount_cents: 45,
            precise_amount_cents: 45.16129032258064
          )
        end
      end

      context "when trial period end after period end" do
        let(:trial_duration) do
          (subscription.started_at.to_date - previous_subscription.started_at.to_date).to_i + 45
        end

        it "creates a fee with zero amount" do
          result = fees_subscription_service.call

          expect(result.fee).to have_attributes(
            amount_cents: 0,
            precise_amount_cents: 0.0
          )
        end
      end
    end

    context "when new plan is pay in advance" do
      before do
        plan.update(pay_in_advance: true)
        subscription.previous_subscription.update(terminated_at: subscription.started_at)
      end

      let(:boundaries) do
        BillingPeriodBoundaries.new(
          from_datetime: subscription.started_at,
          to_datetime: subscription.started_at.end_of_month,
          timestamp: subscription.started_at.to_i,
          charges_from_datetime: subscription.started_at.beginning_of_day,
          charges_to_datetime: subscription.started_at.end_of_month.end_of_day,
          charges_duration: 30.days
        )
      end

      it "creates a subscription fee" do
        result = fees_subscription_service.call

        expect(result.fee).to have_attributes(
          amount_cents: 55,
          precise_amount_cents: 54.83870967741935
        )
      end
    end
  end

  context "when the first billing is prorated and the draft fee is adjusted" do
    let(:plan) { create(:plan, organization:, amount_cents: 5007, amount_currency: "EUR") }
    let(:started_at) { Time.zone.parse("2022-04-25 00:00:00") }
    let(:invoice) { create(:invoice, :draft, organization:, customer:) }
    let(:boundaries) do
      BillingPeriodBoundaries.new(
        from_datetime: started_at,
        to_datetime: Time.zone.parse("2022-04-30 23:59:59"),
        charges_from_datetime: started_at,
        charges_to_datetime: Time.zone.parse("2022-04-30 23:59:59"),
        charges_duration: 30,
        timestamp: Time.zone.parse("2022-05-01 00:00:00").to_i
      )
    end
    # Holds the columns that Fees::SubscriptionService reads.
    let(:adjusted_fee) do
      unit_precise_amount_cents = BigDecimal(adjustment[:unit_amount] || "0") * 100

      create(
        :adjusted_fee,
        invoice:,
        subscription:,
        fee: nil,
        properties: {from_datetime: boundaries.from_datetime, to_datetime: boundaries.to_datetime},
        adjusted_units: adjustment.key?(:units) && !adjustment.key?(:unit_amount),
        adjusted_amount: adjustment.key?(:units) && adjustment.key?(:unit_amount),
        units: adjustment[:units] || 0,
        unit_amount_cents: unit_precise_amount_cents.round,
        unit_precise_amount_cents:,
        invoice_display_name: adjustment[:invoice_display_name]
      )
    end
    let(:adjusted_subscription_fee) { fees_subscription_service.call.fee.reload }

    before { adjusted_fee }

    # Unlike the estimate and the regeneration:
    # - the precise amount keeps the unrounded prorated amount: 2.5 * 1001.4 = 2503.5
    # - the fee is a new one, so an omitted display name leaves it without a name
    # This group builds the adjusted fee row itself and does not use `stored_fee_attributes`.
    it_behaves_like "an adjusted subscription fee",
      precise_amount_for_units: "2503.5",
      omitted_display_name: nil,
      display_name_only: {
        units: 1,
        unit_amount_cents: 1001,
        precise_unit_amount: "10.01",
        amount_cents: 1001,
        precise_amount_cents: "1001.4"
      }

    context "with units only" do
      let(:adjustment) { {units: 2.5, invoice_display_name: "New name"} }

      it "links the adjusted fee to the new fee" do
        new_fee = adjusted_subscription_fee

        expect(adjusted_fee.reload.fee).to eq(new_fee)
      end
    end
  end
end
