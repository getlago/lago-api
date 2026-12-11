# frozen_string_literal: true

require "rails_helper"

describe "Aggregation - Unique Count Scenarios", transaction: false do
  [
    :postgres,
    :clickhouse
  ].each do |store|
    context "with #{store} store", clickhouse: store == :clickhouse do
      let(:organization) { create(:organization, webhook_url: nil, clickhouse_events_store: store == :clickhouse) }
      let(:customer) { create(:customer, organization:) }

      let(:plan) { create(:plan, organization:, amount_cents: 0) }
      let(:billable_metric) { create(:unique_count_billable_metric, :recurring, organization:) }
      let(:charge) do
        create(:standard_charge, plan:, billable_metric:, properties: {amount: "1", grouped_by: %w[key_1 key_2 key_3]})
      end

      before { charge }

      context "with a historical removal on a prorated grouped charge" do
        let(:organization) do
          create(:organization, webhook_url: nil, clickhouse_events_store: store == :clickhouse, feature_flags:)
        end
        let(:feature_flags) { [] }
        let(:customer) { create(:customer, organization:, currency: "USD", timezone: "UTC") }
        let(:plan) { create(:plan, organization:, amount_cents: 0, amount_currency: "USD") }
        let(:charge) do
          create(:standard_charge, plan:, billable_metric:, prorated: true, properties: {amount: "31", pricing_group_keys: ["region"]})
        end
        let(:subscription) { customer.subscriptions.sole }
        let(:expected_amount_cents) { (store == :postgres) ? 3200 : 3100 }

        around do |example|
          travel_to(Time.utc(2026, 12, 1))
          example.run
        ensure
          travel_back
        end

        before do
          stub_pdf_generation
          create_subscription({
            external_customer_id: customer.external_id,
            external_id: "grouped-unique-count-subscription",
            plan_code: plan.code
          })
          %w[A B].each do |identifier|
            create_event({
              code: billable_metric.code, external_subscription_id: subscription.external_id,
              timestamp: Time.utc(2026, 12, 1).to_i, properties: {item_id: identifier, region: "EU"}
            })
          end
          travel_to(Time.utc(2026, 12, 20)) do
            create_event({
              code: billable_metric.code, external_subscription_id: subscription.external_id,
              timestamp: Time.current.to_i, properties: {item_id: "B", region: "EU", operation_type: "remove"}
            })
          end
          travel_to(Time.utc(2027, 1, 1, 1)) { perform_billing }
        end

        shared_examples "preserves subscription proration" do
          it "keeps the existing current usage and invoice amount" do
            # A is active all January; legacy PostgreSQL also bills B's historical removal for 1/31 * $31 = $1.
            travel_to(Time.utc(2027, 1, 15)) do
              expect(fetch_current_usage(customer:, subscription:)[:customer_usage][:total_amount_cents]).to eq(expected_amount_cents)
            end
            travel_to(Time.utc(2027, 2, 1, 1)) { perform_billing }

            invoice = subscription.invoices.order(created_at: :desc, id: :desc).first
            expect(invoice.total_amount_cents).to eq(expected_amount_cents)
            expect(invoice.fees.charge.sole.amount_cents).to eq(expected_amount_cents)
          end
        end

        include_examples "preserves subscription proration"

        context "with the product catalog enabled" do
          let(:feature_flags) { ["product_catalog"] }

          include_examples "preserves subscription proration"
        end
      end

      context "with prorated current-usage identifier counts" do
        let(:customer) { create(:customer, organization:, currency: "USD", timezone: "UTC") }
        let(:plan) { create(:plan, organization:, amount_cents: 0, amount_currency: "USD") }
        let(:charge) do
          create(:standard_charge, plan:, billable_metric:, prorated: true, properties: {amount: "31", pricing_group_keys: group_keys})
        end
        let(:group_keys) { [] }
        let(:expected_groups) { [] }
        let(:subscription) { customer.subscriptions.sole }

        around do |example|
          travel_to(Time.utc(2027, 1, 1))
          example.run
        ensure
          travel_back
        end

        before do
          stub_pdf_generation
          create_subscription({
            external_customer_id: customer.external_id,
            external_id: "prorated-identifier-subscription",
            plan_code: plan.code
          })
          [[Time.utc(2027, 1, 1), "A"], [Time.utc(2027, 1, 11), "B"]].each do |timestamp, identifier|
            travel_to(timestamp) do
              create_event({
                code: billable_metric.code, external_subscription_id: subscription.external_id,
                timestamp: timestamp.to_i, properties: {item_id: identifier, region: "EU"}
              })
            end
          end
        end

        shared_examples "reports active identifiers without changing pricing" do
          it "reports two identifiers while retaining the prorated amount and invoice count" do
            travel_to(Time.utc(2027, 1, 31, 12)) do
              usage = fetch_current_usage(customer:, subscription:)[:customer_usage]
              # A: 31/31 * $31; B: 21/31 * $31. The 1.67742 pricing quantity is not the identifier count.
              expect(usage[:total_amount_cents]).to eq(5200)
              charge_usage = usage[:charges_usage].sole
              expect(charge_usage.slice(:units, :events_count, :amount_cents)).to eq({"units" => "2.0", "events_count" => 2, "amount_cents" => 5200})
              expect(charge_usage[:grouped_usage].map { it.slice(:grouped_by, :units, :events_count, :amount_cents) }).to eq(expected_groups.as_json)
            end
            travel_to(Time.utc(2027, 2, 1, 1)) { perform_billing }

            expect(subscription.invoices.sole.total_amount_cents).to eq(5200)
            # Non-current-usage invoices retain the existing integer conversion of the prorated count.
            expect(subscription.invoices.sole.fees.charge.sole).to have_attributes(events_count: 1, amount_cents: 5200)
          end
        end

        include_examples "reports active identifiers without changing pricing"

        context "with regional pricing" do
          let(:group_keys) { ["region"] }
          let(:expected_groups) { [{grouped_by: {region: "EU"}, units: "2.0", events_count: 2, amount_cents: 5200}] }

          include_examples "reports active identifiers without changing pricing"
        end
      end

      it "creates fees and keeps the units between periods" do
        travel_to(DateTime.new(2024, 2, 6)) do
          create_subscription(
            {
              external_customer_id: customer.external_id,
              external_id: customer.external_id,
              plan_code: plan.code
            }
          )
        end

        subscription = customer.subscriptions.first

        travel_to(DateTime.new(2024, 2, 7)) do
          create_event({
            code: billable_metric.code,
            external_subscription_id: subscription.external_id,
            properties: {
              "item_id" => "001",
              "key_1" => "2024",
              "key_2" => "Feb",
              "key_3" => "08"
            },
            timestamp: Time.zone.parse("2024-02-07 00:00:00.000").to_f
          })

          create_event({
            code: billable_metric.code,
            external_subscription_id: subscription.external_id,
            properties: {
              "item_id" => "001",
              "key_1" => "2024",
              "key_2" => "Feb",
              "key_3" => "06"
            },
            timestamp: Time.zone.parse("2024-02-07 00:00:02.000").to_f
          })

          create_event({
            code: billable_metric.code,
            external_subscription_id: subscription.external_id,
            properties: {
              "item_id" => "002",
              "key_1" => "2024",
              "key_2" => "Feb",
              "key_3" => "06"
            },
            timestamp: Time.zone.parse("2024-02-07 00:00:03.000").to_f
          })

          fetch_current_usage(customer:)
          expect(json[:customer_usage][:total_amount_cents]).to eq(300)
        end
      end

      context "with in advance charge and group by" do
        let(:charge) do
          create(
            :standard_charge,
            billable_metric:,
            plan:,
            prorated: true,
            pay_in_advance: true,
            properties: {
              amount: "29",
              grouped_by: %w[key_1 key_2 key_3]
            }
          )
        end

        it "creates fees for each events" do
          travel_to(DateTime.new(2024, 2, 1)) do
            create_subscription(
              {
                external_customer_id: customer.external_id,
                external_id: customer.external_id,
                plan_code: plan.code
              }
            )
          end

          subscription = customer.subscriptions.first

          travel_to(DateTime.new(2024, 2, 1)) do
            create_event(
              {
                code: billable_metric.code,
                external_subscription_id: subscription.external_id,
                properties: {
                  "item_id" => "001",
                  "operation_type" => "remove",
                  "key_1" => "2024",
                  "key_2" => "Feb",
                  "key_3" => "06"
                },
                timestamp: Time.zone.parse("2024-02-01T01:00:00").to_f
              }
            )

            expect(Fee.count).to eq(1)

            fetch_current_usage(customer:)
            expect(json[:customer_usage][:total_amount_cents]).to eq(0)

            create_event(
              {
                code: billable_metric.code,
                external_subscription_id: subscription.external_id,
                properties: {
                  "item_id" => "001",
                  "operation_type" => "add",
                  "key_1" => "2024",
                  "key_2" => "Feb",
                  "key_3" => "06"
                },
                timestamp: Time.zone.parse("2024-02-01T01:00:10").to_f
              }
            )

            expect(Fee.count).to eq(2)

            fetch_current_usage(customer:)
            expect(json[:customer_usage][:total_amount_cents]).to eq(2900)
          end

          travel_to(DateTime.new(2024, 2, 2)) do
            create_event(
              {
                code: billable_metric.code,
                external_subscription_id: subscription.external_id,
                properties: {
                  "item_id" => "001",
                  "operation_type" => "add",
                  "key_1" => "2024",
                  "key_2" => "Feb",
                  "key_3" => "06"
                },
                timestamp: Time.zone.parse("2024-02-02T01:00:00").to_f
              }
            )

            expect(Fee.count).to eq(3)

            fetch_current_usage(customer:)
            expect(json[:customer_usage][:total_amount_cents]).to eq(2900)
          end

          travel_to(DateTime.new(2024, 2, 3)) do
            create_event(
              {
                code: billable_metric.code,
                external_subscription_id: subscription.external_id,
                properties: {
                  "item_id" => "001",
                  "operation_type" => "remove",
                  "key_1" => "2024",
                  "key_2" => "Feb",
                  "key_3" => "06"
                },
                timestamp: Time.zone.parse("2024-02-03T01:00:00").to_f
              }
            )

            expect(Fee.count).to eq(4)

            fetch_current_usage(customer:)
            expect(json[:customer_usage][:total_amount_cents]).to eq(2900)
          end
        end
      end

      context "with prorated in advance charge" do
        let(:charge) do
          create(
            :standard_charge,
            plan:,
            billable_metric:,
            prorated: true,
            pay_in_advance: true,
            properties: {amount: "1"}
          )
        end

        it "returns the expected result" do
          travel_to(DateTime.new(2024, 2, 23, 1)) do
            create_subscription(
              {
                external_customer_id: customer.external_id,
                external_id: customer.external_id,
                plan_code: plan.code,
                billing_time: "calendar"
              }
            )
          end

          subscription = customer.subscriptions.first

          travel_to(DateTime.new(2024, 2, 23, 1, 2)) do
            create_event(
              {
                code: billable_metric.code,
                external_subscription_id: subscription.external_id,
                properties: {"item_id" => "seat_1"},
                timestamp: Time.zone.parse("2024-02-23T01:02:00").to_f
              }
            )

            expect(Fee.count).to eq(1)

            fetch_current_usage(customer:)
            expect(json[:customer_usage][:total_amount_cents]).to eq(24)
            expect(json[:customer_usage][:charges_usage].first[:units]).to eq("1.0")
            expect(json[:customer_usage][:charges_usage].first[:amount_cents]).to eq(24) # (7 / 29) * 1
          end

          travel_to(DateTime.new(2024, 2, 29, 1, 1)) do
            create_event(
              {
                code: billable_metric.code,
                external_subscription_id: subscription.external_id,
                properties: {"item_id" => "seat_1", "operation_type" => "remove"},
                timestamp: Time.zone.parse("2024-02-29T01:01:00").to_f
              }
            )

            expect(Fee.count).to eq(2)

            fetch_current_usage(customer:)
            expect(json[:customer_usage][:total_amount_cents]).to eq(24)
            expect(json[:customer_usage][:charges_usage].first[:units]).to eq("0.0")
            expect(json[:customer_usage][:charges_usage].first[:amount_cents]).to eq(24) # (7 / 29) * 1
          end

          travel_to(DateTime.new(2024, 2, 29, 1, 2)) do
            # NOTE: Remove once again the seat, it should not impact the current usage
            create_event(
              {
                code: billable_metric.code,
                external_subscription_id: subscription.external_id,
                properties: {"item_id" => "seat_1", "operation_type" => "remove"},
                timestamp: Time.zone.parse("2024-02-29T01:02:00").to_f
              }
            )

            expect(Fee.count).to eq(3)

            fetch_current_usage(customer:)
            expect(json[:customer_usage][:total_amount_cents]).to eq(24)
            expect(json[:customer_usage][:charges_usage].first[:units]).to eq("0.0")
            expect(json[:customer_usage][:charges_usage].first[:amount_cents]).to eq(24) # (7 / 29) * 1
          end
        end
      end

      context "with in advance charge" do
        let(:charge) do
          create(
            :standard_charge,
            plan:,
            billable_metric:,
            prorated: false,
            pay_in_advance: true,
            properties: {amount: "1"}
          )
        end

        it "returns the expected result" do
          travel_to(DateTime.new(2024, 2, 23, 1)) do
            create_subscription(
              {
                external_customer_id: customer.external_id,
                external_id: customer.external_id,
                plan_code: plan.code,
                billing_time: "calendar",
                started_at: Time.zone.parse("2024-02-01T01:00:00")
              }
            )
          end

          subscription = customer.subscriptions.first

          travel_to(DateTime.new(2024, 2, 23, 1, 2)) do
            create_event(
              {
                code: billable_metric.code,
                external_subscription_id: subscription.external_id,
                properties: {"item_id" => "seat_1"},
                timestamp: Time.zone.parse("2024-02-23T01:02:00").to_f
              }
            )

            expect(Fee.count).to eq(1)

            fetch_current_usage(customer:)
            expect(json[:customer_usage][:total_amount_cents]).to eq(100)
            expect(json[:customer_usage][:charges_usage].first[:units]).to eq("1.0")
            expect(json[:customer_usage][:charges_usage].first[:amount_cents]).to eq(100)
          end

          travel_to(DateTime.new(2024, 2, 26, 1, 1)) do
            create_event(
              {
                code: billable_metric.code,
                external_subscription_id: subscription.external_id,
                properties: {"item_id" => "seat_1", "operation_type" => "remove"},
                timestamp: Time.zone.parse("2024-02-26T01:01:00").to_f
              }
            )

            expect(Fee.count).to eq(2)

            fetch_current_usage(customer:)
            expect(json[:customer_usage][:total_amount_cents]).to eq(100)
            expect(json[:customer_usage][:charges_usage].first[:units]).to eq("0.0")
            expect(json[:customer_usage][:charges_usage].first[:amount_cents]).to eq(100)
          end

          travel_to(DateTime.new(2024, 2, 26, 1, 2)) do
            create_event(
              {
                code: billable_metric.code,
                external_subscription_id: subscription.external_id,
                properties: {"item_id" => "seat_2"},
                timestamp: Time.zone.parse("2024-02-26T01:01:00").to_f
              }
            )

            expect(Fee.count).to eq(3)

            fetch_current_usage(customer:)
            expect(json[:customer_usage][:total_amount_cents]).to eq(100)
            expect(json[:customer_usage][:charges_usage].first[:units]).to eq("1.0")
            expect(json[:customer_usage][:charges_usage].first[:amount_cents]).to eq(100)
          end
        end
      end
    end
  end
end
