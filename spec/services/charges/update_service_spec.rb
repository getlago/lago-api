# frozen_string_literal: true

require "rails_helper"

RSpec.describe Charges::UpdateService do
  let(:update_service) { described_class.new(charge:, params:, cascade_options:, cascade_updates:) }
  let(:cascade_updates) { false }

  let(:plan) { create(:plan) }
  let(:organization) { plan.organization }
  let(:cascade_options) do
    {
      cascade: false
    }
  end

  describe "#call" do
    subject(:result) { update_service.call }

    context "when charge is missing" do
      let(:charge) { nil }
      let(:params) { {} }

      it "returns an error" do
        expect(result).not_to be_success
        expect(result.error.error_code).to eq("charge_not_found")
      end
    end

    context "when updating code to one that already exists on the plan" do
      let(:sum_billable_metric) { create(:sum_billable_metric, organization:, recurring: true) }
      let(:charge) do
        create(:standard_charge, plan:, organization:, billable_metric: sum_billable_metric, code: "original_code")
      end
      let(:cascade_options) { {cascade: false} }
      let(:params) do
        {
          id: charge.id,
          billable_metric_id: sum_billable_metric.id,
          charge_model: "standard",
          code: "taken_code",
          properties: {amount: "100"}
        }
      end

      before do
        create(:standard_charge, plan:, organization:, billable_metric: sum_billable_metric, code: "taken_code")
      end

      it "returns a validation failure" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages).to eq({code: ["value_already_exist"]})
      end
    end

    context "when charge exists" do
      let(:sum_billable_metric) { create(:sum_billable_metric, organization:, recurring: true) }
      let(:charge) do
        create(
          :standard_charge,
          plan:,
          organization:,
          billable_metric_id: sum_billable_metric.id,
          amount_currency: "USD",
          properties: {
            amount: "300"
          }
        )
      end
      let(:billable_metric_filter) do
        create(
          :billable_metric_filter,
          billable_metric: sum_billable_metric,
          key: "payment_method",
          values: %w[card physical]
        )
      end
      let(:params) do
        {
          id: charge.id,
          billable_metric_id: sum_billable_metric.id,
          charge_model: "standard",
          pay_in_advance: true,
          prorated: true,
          invoiceable: false,
          accepts_target_wallet: true,
          properties: {
            amount: "400"
          }.merge(pricing_group_keys).merge(presentation_group_keys),
          applied_pricing_unit: applied_pricing_unit_params,
          filters: [
            {
              invoice_display_name: "Card filter",
              properties: {amount: "90"},
              values: {billable_metric_filter.key => ["card"]}
            }
          ]
        }
      end

      let(:applied_pricing_unit_params) do
        {
          conversion_rate: 2.5
        }
      end

      let(:presentation_group_keys) { {} }
      let(:pricing_group_keys) { {} }

      before { create(:applied_pricing_unit, pricing_unitable: charge, conversion_rate: 1.1) }

      it "updates existing charge" do
        subject

        expect(charge.reload).to have_attributes(
          prorated: true,
          properties: {"amount" => "400"}
        )

        expect(charge.filters.first).to have_attributes(
          invoice_display_name: "Card filter",
          properties: {"amount" => "90"}
        )
        expect(charge.filters.first.values.first).to have_attributes(
          billable_metric_filter_id: billable_metric_filter.id,
          values: ["card"]
        )
      end

      it "does not update premium attributes" do
        subject

        expect(charge.reload).to have_attributes(pay_in_advance: true, invoiceable: true, accepts_target_wallet: false)
      end

      context "when premium", :premium do
        it "saves premium attributes" do
          subject

          expect(charge.reload).to have_attributes(pay_in_advance: true, invoiceable: false)
        end

        context "with accepts_target_wallet" do
          context "when events_targeting_wallets is enabled" do
            before do
              charge.organization.update!(premium_integrations: ["events_targeting_wallets"])
            end

            it "updates accepts_target_wallet to true" do
              expect { subject }.to change { charge.reload.accepts_target_wallet }.from(false).to(true)
            end

            context "when accepts_target_wallet is false in params" do
              let(:params) do
                {
                  id: charge.id,
                  charge_model: "standard",
                  accepts_target_wallet: false,
                  properties: {amount: "400"}
                }
              end

              it "updates accepts_target_wallet to false" do
                charge.update!(accepts_target_wallet: true)

                expect { subject }.to change { charge.reload.accepts_target_wallet }.from(true).to(false)
              end
            end

            context "when accepts_target_wallet is nil in params" do
              let(:params) do
                {
                  id: charge.id,
                  charge_model: "standard",
                  properties: {amount: "400"}
                }
              end

              it "does not update accepts_target_wallet" do
                charge.update!(accepts_target_wallet: true)

                expect { subject }.not_to change { charge.reload.accepts_target_wallet }
              end
            end
          end

          context "when events_targeting_wallets is not enabled" do
            it "does not update accepts_target_wallet" do
              expect { subject }.not_to change { charge.reload.accepts_target_wallet }
            end
          end
        end
      end

      context "with code in the params" do
        let(:params) do
          {
            id: charge.id,
            charge_model: "standard",
            code: "updated_code",
            properties: {amount: "400"}
          }
        end

        it "updates charge code" do
          expect { subject }.to change { charge.reload.code }.to("updated_code")
        end

        context "when plan is attached to subscriptions" do
          before { create(:subscription, plan:) }

          it "does not update charge code" do
            expect { subject }.not_to change { charge.reload.code }
          end
        end
      end

      context "when cascade is true" do
        let(:cascade_options) do
          {
            cascade: true,
            equal_properties: true,
            equal_applied_pricing_unit_rate: true
          }
        end

        it "updates charge properties" do
          subject

          expect(charge.reload).to have_attributes(properties: {"amount" => "400"})
        end

        it "does not cascade filters via this service" do
          # Filters in cascade mode are dispatched per-filter via
          # ChargeFilters::CascadeJob — they must not be processed here.
          allow(ChargeFilters::CreateOrUpdateBatchService).to receive(:call)

          subject

          expect(ChargeFilters::CreateOrUpdateBatchService).not_to have_received(:call)
        end

        it "updates applied pricing unit's conversion rate" do
          expect { subject }.to change(charge.applied_pricing_unit, :conversion_rate).to(2.5)
        end

        context "with code in the params" do
          let(:params) do
            {
              id: charge.id,
              charge_model: "standard",
              code: "new_charge_code",
              properties: {amount: "400"}
            }
          end

          it "updates charge code" do
            expect { subject }.to change { charge.reload.code }.to("new_charge_code")
          end
        end

        context "with presentation_group_keys in the properties" do
          let(:presentation_group_keys) do
            {presentation_group_keys: [{"value" => "region", "options" => {"display_in_invoice" => true}}]}
          end

          it "apply the value to the charge" do
            expect { subject }.to change { charge.reload.properties["presentation_group_keys"] }
              .from(nil).to([{"value" => "region", "options" => {"display_in_invoice" => true}}])
          end
        end

        context "with pricing_group_keys in the properties" do
          let(:pricing_group_keys) { {pricing_group_keys: ["cloud"]} }

          it "apply the value to the charge" do
            expect { subject }.to change { charge.reload.pricing_group_keys }
              .from(nil).to(["cloud"])
          end
        end

        context "with charge properties already overridden" do
          let(:cascade_options) do
            {
              cascade: true,
              equal_properties: false
            }
          end

          it "does not update charge properties" do
            expect { subject }.not_to change { charge.reload.properties }
          end

          context "with presentation_group_keys in the properties" do
            let(:presentation_group_keys) do
              {presentation_group_keys: [{"value" => "region", "options" => {"display_in_invoice" => true}}]}
            end

            it "apply the value to the charge" do
              expect { subject }.to change { charge.reload.properties["presentation_group_keys"] }
                .from(nil).to([{"value" => "region", "options" => {"display_in_invoice" => true}}])
            end

            context "when charge has a presentation_group_keys" do
              let(:charge) do
                create(
                  :standard_charge,
                  plan:,
                  billable_metric_id: sum_billable_metric.id,
                  amount_currency: "USD",
                  properties: {
                    amount: "300",
                    presentation_group_keys: [{value: "department"}]
                  }
                )
              end

              it "overrides the keys" do
                expect { subject }.to change { charge.reload.properties["presentation_group_keys"] }
                  .from([{"value" => "department"}])
                  .to([{"value" => "region", "options" => {"display_in_invoice" => true}}])
              end
            end
          end

          context "with pricing_group_keys in the properties" do
            let(:pricing_group_keys) { {pricing_group_keys: ["cloud"]} }

            it "apply the value to the charge" do
              expect { subject }.to change { charge.reload.pricing_group_keys }
                .from(nil).to(["cloud"])
            end

            context "when charge has a pricing_group_keys" do
              let(:charge) do
                create(
                  :standard_charge,
                  plan:,
                  billable_metric_id: sum_billable_metric.id,
                  amount_currency: "USD",
                  properties: {
                    amount: "300",
                    pricing_group_keys: ["region"]
                  }
                )
              end

              it "overrides the keys" do
                expect { subject }.to change { charge.reload.pricing_group_keys }
                  .from(["region"]).to(["cloud"])
              end
            end
          end

          context "with legacy grouped_by in the properties" do
            let(:pricing_group_keys) { {grouped_by: ["cloud"]} }

            it "apply the value to the charge" do
              expect { subject }.to change { charge.reload.pricing_group_keys }
                .from(nil).to(["cloud"])
            end

            context "when charge has a grouped_by" do
              let(:charge) do
                create(
                  :standard_charge,
                  plan:,
                  billable_metric_id: sum_billable_metric.id,
                  amount_currency: "USD",
                  properties: {
                    amount: "300",
                    grouped_by: ["region"]
                  }
                )
              end

              it "overrides the keys" do
                expect { subject }.to change { charge.reload.pricing_group_keys }
                  .from(["region"]).to(["cloud"])
              end
            end
          end
        end

        context "when applied pricing unit params are invalid" do
          let(:applied_pricing_unit_params) do
            {
              conversion_rate: -1
            }
          end

          it "fails with a validation error" do
            expect(result).to be_failure
            expect(result.error.messages).to match(conversion_rate: ["value_is_out_of_range"])
          end

          it "does not update applied pricing unit's conversion rate" do
            expect { subject }.not_to change { charge.applied_pricing_unit.reload.conversion_rate }
          end
        end
      end

      context "with cascade_updates" do
        let(:cascade_updates) { true }
        let(:child_plan) { create(:plan, organization:, parent: plan) }
        let(:child_charge) { create(:standard_charge, plan: child_plan, organization:, billable_metric: sum_billable_metric, parent: charge) }

        before do
          create(:subscription, plan: child_plan, status: :active)
          child_charge
        end

        it "triggers charge-level cascade via Charges::UpdateChildrenJob (without filters)" do
          subject

          expect(Charges::UpdateChildrenJob).to have_been_enqueued.with(
            params: {
              "code" => charge.code,
              "charge_model" => "standard",
              "properties" => {"amount" => "400"},
              "applied_pricing_unit" => {"conversion_rate" => 2.5},
              "accepts_target_wallet" => true
            },
            old_parent_attrs: hash_including("id" => charge.id),
            old_parent_applied_pricing_unit_attrs: anything
          )
        end

        context "when charge has no children" do
          before { child_charge.update!(parent_id: nil) }

          it "does not trigger cascade update" do
            subject

            expect(Charges::UpdateChildrenJob).not_to have_been_enqueued
          end
        end

        context "when the cascaded attributes are unchanged" do
          let(:params) do
            {
              id: charge.id,
              billable_metric_id: sum_billable_metric.id,
              charge_model: "standard",
              invoice_display_name: "Renamed charge",
              properties: {amount: "300"},
              applied_pricing_unit: {conversion_rate: 1.1}
            }
          end

          let(:child_charge) do
            create(
              :standard_charge,
              plan: child_plan,
              organization:,
              billable_metric: sum_billable_metric,
              parent: charge,
              code: child_code,
              properties: {amount: "300"}
            )
          end
          let(:child_code) { charge.code }
          let(:cascade_jobs) { [Charges::UpdateChildrenJob, Charges::UpdateChildrenBatchJob] }

          it "does not trigger cascade update" do
            subject

            expect(Charges::UpdateChildrenJob).not_to have_been_enqueued
          end

          context "when a child missed an earlier code change" do
            let(:child_code) { "old_code" }

            it "triggers cascade update" do
              subject

              expect(Charges::UpdateChildrenJob).to have_been_enqueued.once
            end
          end

          context "when only the code changes" do
            let(:params) { super().merge(code: "new_code") }

            it "cascades the new code" do
              subject

              expect(Charges::UpdateChildrenJob).to have_been_enqueued.with(
                params: hash_including("code" => "new_code"),
                old_parent_attrs: hash_including("id" => charge.id),
                old_parent_applied_pricing_unit_attrs: anything
              )
            end
          end

          context "when only the conversion rate changes" do
            let(:params) { super().merge(applied_pricing_unit: {conversion_rate: 2.5}) }
            let(:child_conversion_rate) { 1.1 }

            before { create(:applied_pricing_unit, pricing_unitable: child_charge, conversion_rate: child_conversion_rate) }

            it "updates the conversion rate of the child" do
              perform_enqueued_jobs(only: cascade_jobs) { subject }

              expect(child_charge.reload.applied_pricing_unit.conversion_rate).to eq(2.5)
            end

            context "when the child has its own conversion rate" do
              let(:child_conversion_rate) { 3 }

              it "keeps the conversion rate of the child" do
                perform_enqueued_jobs(only: cascade_jobs) { subject }

                expect(child_charge.reload.applied_pricing_unit.conversion_rate).to eq(3)
              end
            end
          end

          context "with events_targeting_wallets enabled", :premium do
            before { organization.update!(premium_integrations: ["events_targeting_wallets"]) }

            context "when only accepts_target_wallet changes" do
              let(:params) { super().merge(accepts_target_wallet: true) }

              it "updates accepts_target_wallet of the child" do
                perform_enqueued_jobs(only: cascade_jobs) { subject }

                expect(child_charge.reload.accepts_target_wallet).to be(true)
              end
            end

            context "when the request does not set accepts_target_wallet and the child differs" do
              let(:params) { super().merge(properties: {amount: "400"}) }

              before { child_charge.update!(accepts_target_wallet: true) }

              it "cascades the price and keeps accepts_target_wallet of the child" do
                perform_enqueued_jobs(only: cascade_jobs) { subject }

                expect(child_charge.reload).to have_attributes(properties: {"amount" => "400"}, accepts_target_wallet: true)
              end
            end
          end

          context "when only the filters change" do
            let(:params) do
              super().merge(
                filters: [
                  {
                    invoice_display_name: "Card filter",
                    properties: {amount: "90"},
                    values: {billable_metric_filter.key => ["card"]}
                  }
                ]
              )
            end

            it "triggers the filter cascade only" do
              subject

              expect(ChargeFilters::CascadeJob).to have_been_enqueued
              expect(Charges::UpdateChildrenJob).not_to have_been_enqueued
            end
          end
        end
      end

      context "without cascade_updates when charge has children" do
        let(:child_plan) { create(:plan, organization:, parent: plan) }
        let(:child_charge) { create(:standard_charge, plan: child_plan, organization:, billable_metric: sum_billable_metric, parent: charge) }

        before do
          create(:subscription, plan: child_plan, status: :active)
          child_charge
        end

        it "does not trigger cascade update" do
          subject

          expect(Charges::UpdateChildrenJob).not_to have_been_enqueued
        end
      end
    end

    context "with notify_plan_update" do
      subject(:result) { described_class.call(charge:, params:, notify_plan_update:) }

      let(:notify_plan_update) { true }
      let(:sum_billable_metric) { create(:sum_billable_metric, organization:, recurring: true) }
      let(:charge) { create(:standard_charge, plan:, organization:, billable_metric: sum_billable_metric, code: "notified") }
      let(:params) { {charge_model: "standard", properties: {amount: "25"}} }

      before do
        allow(Utils::ActivityLog).to receive(:available?).and_return(true)
        allow(Utils::KafkaProducer).to receive(:produce_async)
      end

      it "sends the plan.updated webhook, produces the activity log and flags the plan's draft invoices" do
        expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with("plan.updated", plan)

        expect(result.charge.properties).to eq({"amount" => "25"})
        expect(Utils::ActivityLog).to have_produced("plan.updated").after_commit.with(plan)
        expect(Utils::KafkaProducer).to have_received(:produce_async).once
        expect(Plans::FlagDraftInvoicesForRefreshJob).to have_been_enqueued.with(plan.id)
      end

      context "with filters" do
        let(:params) { {charge_model: "standard", properties: {amount: "25"}, filters: [filter_params]} }
        let(:filter_params) { {invoice_display_name: "US", properties: {amount: "5"}, values: {region: ["us"]}} }

        before { create(:billable_metric_filter, billable_metric: sum_billable_metric, key: "region", values: %w[us eu]) }

        it "sends a single plan.updated when the charge is updated with filters" do
          expect { result }.to have_enqueued_job(SendWebhookJob).with("plan.updated", plan).exactly(:once)

          expect(result.charge.filters.count).to eq(1)
          expect(Utils::ActivityLog).to have_produced("plan.updated").after_commit.with(plan)
          expect(Utils::KafkaProducer).to have_received(:produce_async).once
        end
      end

      context "when notify_plan_update is not given" do
        subject(:result) { described_class.call(charge:, params:) }

        it "notifies nothing" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)

          expect(result).to be_success
          expect(Utils::KafkaProducer).not_to have_received(:produce_async)
          expect(Plans::FlagDraftInvoicesForRefreshJob).not_to have_been_enqueued
        end
      end

      context "when the plan is a child plan" do
        let(:plan) { create(:plan, parent: create(:plan)) }

        it "notifies nothing" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)

          expect(result).to be_success
          expect(Utils::KafkaProducer).not_to have_received(:produce_async)
          expect(Plans::FlagDraftInvoicesForRefreshJob).not_to have_been_enqueued
        end
      end

      context "when the charge is not found" do
        subject(:result) { described_class.call(charge: nil, params:, notify_plan_update:) }

        it "notifies nothing and does not raise" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)

          expect(result.error.error_code).to eq("charge_not_found")
          expect(Utils::KafkaProducer).not_to have_received(:produce_async)
          expect(Plans::FlagDraftInvoicesForRefreshJob).not_to have_been_enqueued
        end
      end

      context "when the update fails" do
        let(:params) { {charge_model: "standard", properties: {amount: "25"}, tax_codes: ["unknown_tax"]} }

        it "notifies nothing" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)

          expect(result.error.error_code).to eq("tax_not_found")
          expect(Utils::KafkaProducer).not_to have_received(:produce_async)
          expect(Plans::FlagDraftInvoicesForRefreshJob).not_to have_been_enqueued
        end
      end
    end

    context "when an agent storefront sells the plan", :premium do
      let(:plan) { create(:plan, amount_cents: 0) }
      let(:sum_billable_metric) { create(:sum_billable_metric, organization:, recurring: true) }
      let(:charge) { create(:standard_charge, plan:, organization:, billable_metric: sum_billable_metric) }
      let(:params) { {charge_model: "standard", properties: {amount: "1"}, min_amount_cents: 100} }

      before { create(:agent_storefront_integration, organization:).update!(plans: [{plan_code: plan.code}]) }

      it "refuses a charge minimum and keeps the charge" do
        expect(result).to be_failure
        expect(result.error.code).to eq("plan_sold_by_agent_storefront")
        expect(charge.reload.min_amount_cents).to eq(0)
      end
    end
  end
end
