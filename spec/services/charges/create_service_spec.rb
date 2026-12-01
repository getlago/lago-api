# frozen_string_literal: true

require "rails_helper"

RSpec.describe Charges::CreateService do
  let(:create_service) { described_class.new(plan:, params:) }

  let_it_be(:organization, refind: true) { create_default(:organization) }
  let_it_be(:plan, refind: true) { create(:plan) }

  describe "#call" do
    subject(:result) { create_service.call }

    context "when plan is not found" do
      let(:plan) { nil }
      let(:params) { {} }

      it "returns an error" do
        expect(result).not_to be_success
        expect(result.error.error_code).to eq("plan_not_found")
      end
    end

    context "when billable metric is not found" do
      let(:params) { {billable_metric_id: "non-existing-id"} }

      it "returns an error" do
        expect(result).not_to be_success
        expect(result.error.error_code).to eq("billable_metric_not_found")
      end
    end

    context "when a charge with the same code already exists on the plan" do
      let(:sum_billable_metric) { create(:sum_billable_metric, organization:, recurring: true) }

      let(:params) do
        {
          billable_metric_id: sum_billable_metric.id,
          code: "existing_code",
          charge_model: "standard",
          properties: {amount: "100"}
        }
      end

      before do
        create(:standard_charge, plan:, organization:, billable_metric: sum_billable_metric, code: "existing_code")
      end

      it "returns a validation failure" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages).to eq({code: ["value_already_exist"]})
      end
    end

    context "when plan exists" do
      let(:sum_billable_metric) { create(:sum_billable_metric, organization:, recurring: true) }

      context "when params are invalid" do
        let(:params) do
          {
            billable_metric_id: sum_billable_metric.id,
            code: "invalid_charge",
            charge_model: "graduated_percentage",
            properties: {
              graduated_percentage_ranges: [
                {
                  from_value: 0,
                  to_value: 10,
                  rate: "3",
                  flat_amount: "0"
                },
                {
                  from_value: 11,
                  to_value: nil,
                  rate: "2",
                  flat_amount: "3"
                }
              ]
            }
          }
        end

        it "returns an error" do
          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages[:charge_model]).to eq(["graduated_percentage_requires_premium_license"])
        end

        it "does not create charge" do
          expect { subject }.not_to change(Charge, :count)
        end
      end

      context "when params are valid" do
        let!(:parent_charge) { create(:standard_charge) }
        let(:pricing_unit) { create(:pricing_unit, organization:) }
        let(:billable_metric_filter) do
          create(
            :billable_metric_filter,
            billable_metric: sum_billable_metric,
            key: "payment_method",
            values: %w[card physical]
          )
        end
        let(:properties) { {} }

        let(:params) do
          {
            applied_pricing_unit: applied_pricing_unit_params,
            billable_metric_id: sum_billable_metric.id,
            code: "my_charge_code",
            charge_model: "standard",
            pay_in_advance: false,
            prorated: true,
            invoiceable: true,
            parent_id: parent_charge.id,
            min_amount_cents: 10,
            accepts_target_wallet: true,
            filters: [
              {
                invoice_display_name: "Card filter",
                properties: {amount: "90"},
                values: {billable_metric_filter.key => ["card"]}
              }
            ],
            properties: properties
          }
        end

        let(:applied_pricing_unit_params) do
          {
            code: pricing_unit.code,
            conversion_rate: rand(0.1..5.0)
          }
        end

        it "creates new charge" do
          expect { subject }.to change(Charge, :count).by(1)
        end

        it "sets correctly attributes" do
          subject

          created_charge = plan.reload.charges.first
          expect(created_charge).to have_attributes(
            organization_id: organization.id,
            code: "my_charge_code",
            prorated: true,
            pay_in_advance: false,
            parent_id: parent_charge.id,
            properties: {"amount" => "0"}
          )

          created_filter = created_charge.filters.first
          expect(created_filter).to have_attributes(
            invoice_display_name: "Card filter",
            properties: {"amount" => "90"}
          )

          created_filter_value = created_charge.filters.first.values.first
          expect(created_filter_value).to have_attributes(
            billable_metric_filter_id: billable_metric_filter.id,
            values: ["card"]
          )
        end

        context "when presentation_group_keys are present in properties" do
          let(:properties) do
            {amount: "0", presentation_group_keys: [{"value" => "department"}, {"value" => "region"}]}
          end

          it "sets correctly attributes" do
            subject

            created_charge = plan.reload.charges.first
            expect(created_charge).to have_attributes(
              properties: {"amount" => "0", "presentation_group_keys" => [{"value" => "department"}, {"value" => "region"}]}
            )
          end
        end

        context "when premium", :premium do
          it "assigns premium attributes values from params" do
            expect(result.charge)
              .to be_persisted
              .and have_attributes(invoiceable: true, min_amount_cents: 10)
          end

          context "with accepts_target_wallet" do
            context "when events_targeting_wallets is enabled" do
              let(:plan) { create(:plan) }

              before do
                organization.update!(premium_integrations: ["events_targeting_wallets"])
              end

              it "sets accepts_target_wallet from params" do
                expect(result.charge).to be_persisted
                expect(result.charge.accepts_target_wallet).to be true
              end
            end

            context "when events_targeting_wallets is not enabled" do
              it "does not set accepts_target_wallet" do
                expect(result.charge).to be_persisted
                expect(result.charge.accepts_target_wallet).to be false
              end
            end
          end

          context "when applied pricing unit params are valid" do
            it "creates applied pricing unit" do
              expect { subject }.to change(AppliedPricingUnit, :count).by(1)
            end
          end

          context "when applied pricing unit params are invalid" do
            let(:applied_pricing_unit_params) do
              {
                code: "non-existing-code",
                conversion_rate: -5
              }
            end

            it "fails with a validation error" do
              expect(result).to be_failure

              expect(result.error.messages).to match(
                conversion_rate: ["value_is_out_of_range"],
                pricing_unit: ["relation_must_exist"]
              )
            end

            it "does not create charge" do
              expect { subject }.not_to change(Charge, :count)
            end

            it "does not create applied pricing unit" do
              expect { subject }.not_to change(AppliedPricingUnit, :count)
            end
          end
        end

        context "when freemium" do
          it "assigns premium attributes default values no matter of values in params" do
            expect(result.charge)
              .to be_persisted
              .and have_attributes(invoiceable: true, min_amount_cents: 0)
          end

          it "does not create applied pricing units" do
            expect { subject }.not_to change(AppliedPricingUnit, :count)
          end

          it "ignores accepts_target_wallet from params" do
            expect(result.charge).to be_persisted
            expect(result.charge.accepts_target_wallet).to be false
          end
        end
      end
    end

    context "with notify_plan_update" do
      subject(:result) { described_class.call(plan:, params:, notify_plan_update:) }

      let(:notify_plan_update) { true }
      let(:sum_billable_metric) { create(:sum_billable_metric, organization:, recurring: true) }
      let(:params) { {billable_metric_id: sum_billable_metric.id, code: "notified", charge_model: "standard", properties: {amount: "100"}} }
      let(:customer) { create(:customer, organization:) }
      let(:invoice) { create(:invoice, :draft, organization:, customer:) }
      let(:other_invoice) { create(:invoice, :draft, organization:, customer:) }

      before do
        allow(Utils::ActivityLog).to receive(:available?).and_return(true)
        allow(Utils::KafkaProducer).to receive(:produce_async)

        subscription = create(:subscription, organization:, customer:, plan: plan || create(:plan, organization:))
        other_subscription = create(:subscription, organization:, customer:, plan: create(:plan, organization:))
        create(:invoice_subscription, organization:, invoice:, subscription:)
        create(:invoice_subscription, organization:, invoice: other_invoice, subscription: other_subscription)
      end

      it "sends the plan.updated webhook, produces the activity log and flags the plan's draft invoices" do
        expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with("plan.updated", plan)

        expect(result).to be_success
        expect(Utils::ActivityLog).to have_produced("plan.updated").after_commit.with(plan)
        expect(Utils::KafkaProducer).to have_received(:produce_async).once
        expect(invoice.reload.ready_to_be_refreshed).to be(true)
        expect(other_invoice.reload.ready_to_be_refreshed).to be(false)
      end

      context "with filters" do
        let(:params) { {billable_metric_id: sum_billable_metric.id, code: "notified", charge_model: "standard", properties: {amount: "100"}, filters: [filter_params]} }
        let(:filter_params) { {invoice_display_name: "US", properties: {amount: "5"}, values: {region: ["us"]}} }

        before { create(:billable_metric_filter, billable_metric: sum_billable_metric, key: "region", values: %w[us eu]) }

        it "sends a single plan.updated when the charge is created with filters" do
          expect { result }.to have_enqueued_job(SendWebhookJob).with("plan.updated", plan).exactly(:once)

          expect(result.charge.filters.count).to eq(1)
          expect(Utils::ActivityLog).to have_produced("plan.updated").after_commit.with(plan)
          expect(Utils::KafkaProducer).to have_received(:produce_async).once
        end
      end

      context "when notify_plan_update is not given" do
        subject(:result) { described_class.call(plan:, params:) }

        it "notifies nothing" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)

          expect(result).to be_success
          expect(Utils::KafkaProducer).not_to have_received(:produce_async)
          expect(invoice.reload.ready_to_be_refreshed).to be(false)
        end
      end

      context "when the plan is a child plan" do
        let(:plan) { create(:plan, organization:, parent: create(:plan, organization:)) }

        it "sends the webhook and flags the draft invoices without an activity log" do
          expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with("plan.updated", plan)

          expect(result).to be_success
          expect(Utils::KafkaProducer).not_to have_received(:produce_async)
          expect(invoice.reload.ready_to_be_refreshed).to be(true)
        end
      end

      context "when the billable metric is not found" do
        let(:params) { {billable_metric_id: "non-existing-id"} }

        it "notifies nothing" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)

          expect(result.error.error_code).to eq("billable_metric_not_found")
          expect(Utils::KafkaProducer).not_to have_received(:produce_async)
          expect(invoice.reload.ready_to_be_refreshed).to be(false)
        end
      end

      context "when the plan is not found" do
        let(:plan) { nil }
        let(:params) { {} }

        it "notifies nothing and does not raise" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)

          expect(result.error.error_code).to eq("plan_not_found")
          expect(Utils::KafkaProducer).not_to have_received(:produce_async)
          expect(invoice.reload.ready_to_be_refreshed).to be(false)
        end
      end

      context "when the charge is invalid" do
        let(:params) do
          {
            billable_metric_id: sum_billable_metric.id,
            code: "invalid",
            charge_model: "graduated_percentage",
            properties: {graduated_percentage_ranges: [{from_value: 0, to_value: nil, rate: "3", flat_amount: "0"}]}
          }
        end

        it "notifies nothing" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)

          expect(result.error.messages[:charge_model]).to eq(["graduated_percentage_requires_premium_license"])
          expect(Utils::KafkaProducer).not_to have_received(:produce_async)
          expect(invoice.reload.ready_to_be_refreshed).to be(false)
        end
      end
    end

    context "when an agent storefront sells the plan", :premium do
      let(:plan) { create(:plan, organization:, amount_cents: 0) }
      let(:sum_billable_metric) { create(:sum_billable_metric, organization:, recurring: true) }
      let(:params) { {billable_metric_id: sum_billable_metric.id, code: "hash_call", charge_model: "standard", properties: {amount: "1"}, min_amount_cents: 100} }

      before { create(:agent_storefront_integration, organization:).update!(plans: [{plan_code: plan.code}]) }

      it "refuses a charge minimum and creates nothing" do
        expect { result }.not_to change(Charge, :count)

        expect(result).to be_failure
        expect(result.error.code).to eq("plan_sold_by_agent_storefront")
      end
    end
  end
end
