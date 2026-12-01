# frozen_string_literal: true

require "rails_helper"

RSpec.describe FixedCharges::CreateService do
  subject(:create_service) { described_class.new(plan:, params:) }

  before_all do
    create_default(:organization)
  end

  let_it_be(:plan, refind: true) { create(:plan) }
  let_it_be(:organization, refind: true) { plan.organization }
  let_it_be(:add_on, refind: true) { create(:add_on, organization:) }

  describe "#call" do
    subject(:result) { create_service.call }

    context "when plan is not found" do
      let(:plan) { nil }
      let(:params) { {} }

      it "returns a failure" do
        expect(result).to be_a_failure
        expect(result.error.error_code).to eq("plan_not_found")
      end
    end

    context "when plan exists" do
      context "when add_on is not found" do
        let(:params) do
          {
            add_on_id: "non-existing-id",
            charge_model: "standard"
          }
        end

        it "returns a failure" do
          expect(result).to be_a_failure
          expect(result.error.error_code).to eq("add_on_not_found")
        end

        it "does not create fixed charge" do
          expect { subject }.not_to change(FixedCharge, :count)
        end
      end

      context "when add_on_code is not found" do
        let(:params) do
          {
            add_on_code: "non-existing-code",
            charge_model: "standard"
          }
        end

        it "returns a failure" do
          expect(result).to be_a_failure
          expect(result.error.error_code).to eq("add_on_not_found")
        end

        it "does not create fixed charge" do
          expect { subject }.not_to change(FixedCharge, :count)
        end
      end

      context "when neither add_on_id nor add_on_code is provided" do
        let(:params) { {charge_model: "standard"} }

        it "returns a validation failure and does not create fixed charge" do
          expect { result }.not_to change(FixedCharge, :count)

          expect(result).to be_a_failure
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages).to eq({add_on_id: ["value_is_mandatory"]})
        end
      end

      context "when add_on_id and add_on_code are blank" do
        let(:params) { {add_on_id: "", add_on_code: "", charge_model: "standard"} }

        it "returns a validation failure and does not create fixed charge" do
          expect { result }.not_to change(FixedCharge, :count)

          expect(result).to be_a_failure
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages).to eq({add_on_id: ["value_is_mandatory"]})
        end
      end

      context "when a fixed charge with the same code already exists on the plan" do
        let(:params) do
          {
            add_on_id: add_on.id,
            code: "existing_code",
            charge_model: "standard",
            properties: {amount: "100"}
          }
        end

        before do
          create(:fixed_charge, plan:, add_on:, code: "existing_code")
        end

        it "returns a validation failure" do
          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages).to eq({code: ["value_already_exist"]})
        end
      end

      context "when params are invalid" do
        let(:params) do
          {add_on_id: add_on.id}
        end

        it "returns a failure" do
          expect(result).to be_a_failure
          expect(result.error).to be_a(BaseService::ValidationFailure)
        end

        it "does not create fixed charge" do
          expect { subject }.not_to change(FixedCharge, :count)
        end
      end

      context "when params are valid" do
        let(:parent_fixed_charge) { create(:fixed_charge, plan:, add_on:) }
        let(:tax1) { create(:tax, organization:, code: "tax1") }
        let(:tax2) { create(:tax, organization:, code: "tax2") }

        before do
          parent_fixed_charge
        end

        context "when using add_on_id" do
          let(:params) do
            {
              add_on_id: add_on.id,
              code: "my_fixed_charge_code",
              charge_model: "standard",
              pay_in_advance: true,
              prorated: true,
              units: 5,
              invoice_display_name: "Custom Display Name",
              parent_id: parent_fixed_charge.id,
              properties: {amount: "100"},
              tax_codes: [tax1.code, tax2.code]
            }
          end

          it "creates new fixed charge" do
            expect { subject }.to change(FixedCharge, :count).by(1)
          end

          it "sets correctly attributes" do
            expect(result.fixed_charge).to have_attributes(
              organization_id: organization.id,
              plan_id: plan.id,
              add_on_id: add_on.id,
              code: "my_fixed_charge_code",
              charge_model: "standard",
              pay_in_advance: true,
              prorated: true,
              units: 5,
              invoice_display_name: "Custom Display Name",
              parent_id: parent_fixed_charge.id,
              properties: {"amount" => "100"}
            )
          end

          it "applies taxes when tax_codes are provided" do
            expect { subject }.to change(FixedCharge::AppliedTax, :count).by(2)

            expect(result.fixed_charge.taxes.pluck(:code)).to match_array([tax1.code, tax2.code])
          end

          it "returns success result" do
            expect(result).to be_success
            expect(result.fixed_charge).to be_persisted
          end
        end

        context "when using add_on_code" do
          let(:params) do
            {
              add_on_code: add_on.code,
              code: "add_on_code_fixed_charge",
              charge_model: "graduated",
              pay_in_advance: false,
              prorated: false,
              units: 10
            }
          end

          it "creates new fixed charge" do
            expect { subject }.to change(FixedCharge, :count).by(1)
          end

          it "sets correctly attributes" do
            expect(result.fixed_charge).to have_attributes(
              add_on_id: add_on.id,
              charge_model: "graduated",
              pay_in_advance: false,
              prorated: false,
              units: 10
            )
          end
        end

        context "when providing both add_on_id and add_on_code" do
          let(:other_add_on) { create(:add_on, organization:) }
          let(:params) do
            {
              add_on_id: add_on.id,
              add_on_code: other_add_on.code,
              code: "both_ids_fixed_charge",
              charge_model: "standard"
            }
          end

          it "prioritizes add_on_id over add_on_code" do
            expect(result.fixed_charge.add_on_id).to eq(add_on.id)
          end
        end

        context "when no properties are provided" do
          let(:params) do
            {
              add_on_id: add_on.id,
              code: "no_props_fixed_charge",
              charge_model: "standard"
            }
          end

          it "applies default properties" do
            expect(result.fixed_charge.properties).to eq({"amount" => "0"})
          end
        end

        context "when properties are provided" do
          let(:params) do
            {
              add_on_id: add_on.id,
              code: "graduated_fixed_charge",
              charge_model: "graduated",
              properties: {
                graduated_ranges: [
                  {
                    from_value: 0,
                    to_value: 10,
                    per_unit_amount: "2",
                    flat_amount: "5"
                  },
                  {
                    from_value: 11,
                    to_value: nil,
                    per_unit_amount: "1.5",
                    flat_amount: "0"
                  }
                ]
              }
            }
          end

          it "uses provided properties" do
            expect(result.fixed_charge.properties).to eq({
              "graduated_ranges" => [
                {
                  "from_value" => 0,
                  "to_value" => 10,
                  "per_unit_amount" => "2",
                  "flat_amount" => "5"
                },
                {
                  "from_value" => 11,
                  "to_value" => nil,
                  "per_unit_amount" => "1.5",
                  "flat_amount" => "0"
                }
              ]
            })
          end
        end

        context "when no tax_codes are provided" do
          let(:params) do
            {
              add_on_id: add_on.id,
              code: "no_tax_fixed_charge",
              charge_model: "standard"
            }
          end

          it "does not apply any taxes" do
            expect { subject }.not_to change(FixedCharge::AppliedTax, :count)
          end
        end

        context "when tax application fails" do
          let(:params) do
            {
              add_on_id: add_on.id,
              code: "tax_fail_fixed_charge",
              charge_model: "standard",
              tax_codes: ["non-existing-tax"]
            }
          end

          it "rolls back the transaction" do
            expect { subject }.not_to change(FixedCharge, :count)
          end

          it "returns failure result" do
            expect(result).to be_a_failure
            expect(result.error.error_code).to eq("tax_not_found")
          end
        end

        context "with default values" do
          let(:params) do
            {
              add_on_id: add_on.id,
              code: "defaults_fixed_charge",
              charge_model: "volume"
            }
          end

          it "sets default values for optional attributes" do
            expect(result.fixed_charge).to have_attributes(
              pay_in_advance: false,
              prorated: false,
              units: 0,
              invoice_display_name: nil,
              parent_id: nil
            )
          end
        end

        context "when add_on belongs to different organization" do
          let(:other_organization) { create(:organization) }
          let(:other_add_on) { create(:add_on, organization: other_organization) }
          let(:params) do
            {
              add_on_id: other_add_on.id,
              charge_model: "standard"
            }
          end

          it "returns a failure" do
            expect(result).to be_a_failure
            expect(result.error.error_code).to eq("add_on_not_found")
          end
        end

        context "when filtering properties with complex charge model" do
          let(:params) do
            {
              add_on_id: add_on.id,
              code: "filter_props_fixed_charge",
              charge_model: "volume",
              properties: {
                volume_ranges: [
                  {
                    from_value: 0,
                    to_value: nil,
                    per_unit_amount: "1.5",
                    flat_amount: "10"
                  }
                ],
                invalid_property: "should_be_filtered_out"
              }
            }
          end

          it "filters out invalid properties" do
            expect(result.fixed_charge.properties.keys).to eq(["volume_ranges"])
            expect(result.fixed_charge.properties["invalid_property"]).to be_nil
          end
        end

        context "when apply_units_immediately is true" do
          let(:params) do
            {
              add_on_id: add_on.id,
              code: "apply_immediately_fixed_charge",
              charge_model: "standard",
              apply_units_immediately: true
            }
          end

          before do
            allow(FixedCharges::EmitEventsService)
              .to receive(:call!)
          end

          it "creates new fixed charge" do
            expect { result }.to change(FixedCharge, :count).by(1)

            expect(result).to be_success
            expect(result.fixed_charge).to be_persisted
          end

          it "emits fixed charge events for all active subscriptions" do
            result

            expect(FixedCharges::EmitEventsService)
              .to have_received(:call!)
              .with(
                fixed_charge: result.fixed_charge,
                apply_units_immediately: true,
                timestamp: be_within(1.second).of(Time.current.to_i)
              )
              .once
          end
        end

        context "when apply_units_immediately is false" do
          let(:params) do
            {
              add_on_id: add_on.id,
              code: "no_apply_immediately_fixed_charge",
              charge_model: "standard",
              apply_units_immediately: false
            }
          end

          before do
            allow(FixedCharges::EmitEventsService)
              .to receive(:call!)
          end

          it "creates new fixed charge" do
            expect { result }.to change(FixedCharge, :count).by(1)
            expect(result).to be_success
            expect(result.fixed_charge).to be_persisted
          end

          it "emits fixed charge events for active subscriptions with apply_units_immediately false" do
            result

            expect(FixedCharges::EmitEventsService)
              .to have_received(:call!)
              .with(
                fixed_charge: result.fixed_charge,
                apply_units_immediately: false,
                timestamp: be_within(1.second).of(Time.current.to_i)
              )
              .once
          end
        end
      end
    end

    context "when timestamp is provided" do
      subject(:create_service) { described_class.new(plan:, params:, timestamp:) }

      let(:timestamp) { 2.days.ago.to_i }
      let(:params) do
        {
          add_on_id: add_on.id,
          code: "timestamp_fixed_charge",
          charge_model: "standard",
          units: 5,
          properties: {amount: "100"},
          apply_units_immediately: true
        }
      end

      before do
        allow(FixedCharges::EmitEventsService)
          .to receive(:call!)
          .and_call_original
      end

      it "passes the custom timestamp to EmitEventsService" do
        result

        expect(FixedCharges::EmitEventsService)
          .to have_received(:call!)
          .with(
            fixed_charge: result.fixed_charge,
            apply_units_immediately: true,
            timestamp:
          )
          .once
      end
    end

    context "when an agent storefront sells the plan" do
      let(:plan) { create(:plan, organization:, amount_cents: 0) }
      let(:params) { {add_on_id: add_on.id, code: "seat", charge_model: "standard", properties: {amount: "100"}} }

      before { create(:agent_storefront_integration, organization:).update!(plans: [{plan_code: plan.code}]) }

      it "refuses the fixed charge and creates nothing" do
        expect { result }.not_to change(FixedCharge, :count)

        expect(result).to be_failure
        expect(result.error.code).to eq("plan_sold_by_agent_storefront")
      end
    end

    context "with notify_plan_update" do
      subject(:result) { described_class.call(plan:, params:, notify_plan_update:) }

      let(:notify_plan_update) { true }
      let(:params) { {add_on_id: add_on.id, code: "notified_fixed_charge", charge_model: "standard", properties: {amount: "100"}} }
      let(:notified_plan) { plan }
      let(:customer) { create(:customer, organization:) }
      let(:invoice) { create(:invoice, :draft, organization:, customer:) }
      let(:other_invoice) { create(:invoice, :draft, organization:, customer:) }

      before do
        subscription = create(:subscription, organization:, customer:, plan: notified_plan)
        other_subscription = create(:subscription, organization:, customer:, plan: create(:plan, organization:))
        create(:invoice_subscription, organization:, invoice:, subscription:)
        create(:invoice_subscription, organization:, invoice: other_invoice, subscription: other_subscription)
      end

      it "sends the plan.updated webhook after commit, logs the activity and flags the plan's draft invoices" do
        expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with("plan.updated", plan)

        expect(result).to be_success
        expect(Utils::ActivityLog).to have_produced("plan.updated").after_commit.with(plan)
        expect(invoice.reload.ready_to_be_refreshed).to be(true)
        expect(other_invoice.reload.ready_to_be_refreshed).to be(false)
      end

      context "when notify_plan_update is not given" do
        subject(:result) { described_class.call(plan:, params:) }

        it "notifies nothing" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)

          expect(result).to be_success
          expect(Utils::ActivityLog).not_to have_received(:produce)
          expect(invoice.reload.ready_to_be_refreshed).to be(false)
        end
      end

      context "when the plan is a child plan" do
        let(:plan) { create(:plan, organization:, parent: create(:plan, organization:)) }

        it "sends the webhook and flags the draft invoices without an activity log" do
          expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with("plan.updated", notified_plan)

          expect(result).to be_success
          expect(Utils::ActivityLog).not_to have_received(:produce)
          expect(invoice.reload.ready_to_be_refreshed).to be(true)
        end
      end

      context "when the plan is not found" do
        let(:plan) { nil }
        let(:notified_plan) { create(:plan, organization:) }

        it "notifies nothing and does not raise" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)

          expect(result.error.error_code).to eq("plan_not_found")
          expect(Utils::ActivityLog).not_to have_received(:produce)
          expect(invoice.reload.ready_to_be_refreshed).to be(false)
        end
      end

      context "when the write fails" do
        let(:params) { {add_on_id: add_on.id, code: "notified_fixed_charge", charge_model: "standard", units: -1} }

        before do
          allow(Utils::ActivityLog).to receive(:available?).and_return(true)
          allow(Utils::KafkaProducer).to receive(:produce_async)
        end

        it "notifies nothing" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)

          expect(result).to be_failure
          expect(Utils::KafkaProducer).not_to have_received(:produce_async)
          expect(invoice.reload.ready_to_be_refreshed).to be(false)
        end
      end
    end
  end
end
