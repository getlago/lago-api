# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Independent charge and filter management", :premium do
  let(:organization) { create(:organization, webhook_url: nil) }
  let(:customer) { create(:customer, organization:) }
  let(:billable_metric) { create(:sum_billable_metric, organization:, field_name: "value") }

  let(:region_bm_filter) do
    create(:billable_metric_filter, billable_metric:, key: "region", values: %w[us eu asia])
  end
  let(:tier_bm_filter) do
    create(:billable_metric_filter, billable_metric:, key: "tier", values: %w[basic pro enterprise])
  end

  before do
    region_bm_filter
    tier_bm_filter
  end

  describe "Plan level: updating charges and filters" do
    it "produces the same result whether updating plan all-at-once or via independent endpoints" do
      # === APPROACH 1: Create plan with charges and filters all-at-once ===
      create_plan({
        name: "Plan All At Once",
        code: "plan_all_at_once",
        interval: "monthly",
        amount_cents: 10_000,
        amount_currency: "EUR",
        pay_in_advance: false,
        charges: [
          {
            billable_metric_id: billable_metric.id,
            charge_model: "standard",
            code: "all_at_once_charge",
            pay_in_advance: false,
            properties: {amount: "10"},
            filters: [
              {
                invoice_display_name: "US Basic",
                properties: {amount: "5"},
                values: {region: ["us"], tier: ["basic"]}
              },
              {
                invoice_display_name: "EU Pro",
                properties: {amount: "15"},
                values: {region: ["eu"], tier: ["pro"]}
              }
            ]
          }
        ]
      })

      plan_all_at_once = organization.plans.find_by(code: "plan_all_at_once")

      # === APPROACH 2: Create plan, then add charges and filters independently ===
      create_plan({
        name: "Plan Independent",
        code: "plan_independent",
        interval: "monthly",
        amount_cents: 10_000,
        amount_currency: "EUR",
        pay_in_advance: false,
        charges: []
      })

      plan_independent = organization.plans.find_by(code: "plan_independent")

      # Create charge independently
      create_plan_charge(plan_independent, {
        billable_metric_id: billable_metric.id,
        charge_model: "standard",
        code: "independent_charge",
        pay_in_advance: false,
        properties: {amount: "10"}
      })

      plan_independent.reload
      charge = plan_independent.charges.find_by(code: "independent_charge")

      # Create filters independently
      create_plan_charge_filter(plan_independent, charge.code, {
        invoice_display_name: "US Basic",
        properties: {amount: "5"},
        values: {region: ["us"], tier: ["basic"]}
      })

      create_plan_charge_filter(plan_independent, charge.code, {
        invoice_display_name: "EU Pro",
        properties: {amount: "15"},
        values: {region: ["eu"], tier: ["pro"]}
      })

      # === COMPARE RESULTS ===
      plan_all_at_once.reload
      plan_independent.reload

      charge_all_at_once = plan_all_at_once.charges.first
      charge_independent = plan_independent.charges.first

      # Both should have the same structure
      expect(charge_all_at_once.charge_model).to eq(charge_independent.charge_model)
      expect(charge_all_at_once.properties).to eq(charge_independent.properties)
      expect(charge_all_at_once.filters.count).to eq(charge_independent.filters.count)

      # Compare filters by invoice_display_name
      %w[US\ Basic EU\ Pro].each do |filter_name|
        filter_all = charge_all_at_once.filters.find_by(invoice_display_name: filter_name)
        filter_ind = charge_independent.filters.find_by(invoice_display_name: filter_name)

        expect(filter_all.properties).to eq(filter_ind.properties)
        expect(filter_all.to_h).to eq(filter_ind.to_h)
      end
    end

    it "allows updating charges and filters independently with same result as plan update" do
      # Create initial plan with charge and filter
      create_plan({
        name: "Update Test Plan",
        code: "update_test_plan",
        interval: "monthly",
        amount_cents: 10_000,
        amount_currency: "EUR",
        pay_in_advance: false,
        charges: [
          {
            billable_metric_id: billable_metric.id,
            charge_model: "standard",
            code: "test_charge",
            pay_in_advance: false,
            properties: {amount: "10"},
            filters: [
              {
                invoice_display_name: "Original Filter",
                properties: {amount: "5"},
                values: {region: ["us"]}
              }
            ]
          }
        ]
      })

      plan = organization.plans.find_by(code: "update_test_plan")
      charge = plan.charges.first
      filter = charge.filters.first

      # Update charge independently
      update_plan_charge(plan, charge.code, {
        charge_model: "standard",
        properties: {amount: "20"},
        min_amount_cents: 100
      })

      charge.reload
      expect(charge.properties["amount"]).to eq("20")
      expect(charge.min_amount_cents).to eq(100)

      # Update filter independently
      update_plan_charge_filter(plan, charge.code, filter.id, {
        invoice_display_name: "Updated Filter",
        properties: {amount: "25"}
      })

      filter.reload
      expect(filter.invoice_display_name).to eq("Updated Filter")
      expect(filter.properties["amount"]).to eq("25")

      # Add new filter independently
      create_plan_charge_filter(plan, charge.code, {
        invoice_display_name: "New Filter",
        properties: {amount: "30"},
        values: {region: ["eu"]}
      })

      charge.reload
      expect(charge.filters.count).to eq(2)
      expect(charge.filters.pluck(:invoice_display_name)).to match_array(["Updated Filter", "New Filter"])

      # Delete filter independently
      new_filter = charge.filters.find_by(invoice_display_name: "New Filter")
      delete_plan_charge_filter(plan, charge.code, new_filter.id)

      charge.reload
      expect(charge.filters.count).to eq(1)
      expect(charge.filters.first.invoice_display_name).to eq("Updated Filter")
    end

    context "when the plan has a subscription with a draft invoice" do
      include_context "with webhook tracking"

      # SendWebhookJob is only enqueued for an organization with a webhook endpoint.
      let(:organization) { create(:organization, webhook_url:) }
      let(:customer) { create(:customer, organization:, invoice_grace_period: 3) }
      let(:other_customer) { create(:customer, organization:, invoice_grace_period: 3) }
      let(:add_on) { create(:add_on, organization:) }
      let(:webhook_url) { "https://webhooks.example.com/lago" }
      let(:plan_params) do
        {
          name: "Notified Plan",
          code: "notified_plan",
          interval: "monthly",
          amount_cents: 10_000,
          amount_currency: "EUR",
          pay_in_advance: false,
          charges: []
        }
      end
      let(:charge_params) do
        {
          billable_metric_id: billable_metric.id,
          charge_model: "standard",
          code: "notified_charge",
          pay_in_advance: false,
          properties: {amount: "10"}
        }
      end
      let(:filter_params) { {invoice_display_name: "US", properties: {amount: "5"}, values: {region: ["us"]}} }
      let(:fixed_charge_params) do
        {add_on_id: add_on.id, code: "notified_fixed_charge", charge_model: "standard", units: 1, properties: {amount: "10"}}
      end
      let(:plan) { organization.plans.find_by!(code: "notified_plan") }
      let(:draft_invoice) { customer.invoices.sole }
      let(:other_draft_invoice) { other_customer.invoices.sole }

      before do
        travel_to(DateTime.new(2023, 1, 8, 8)) do
          create_plan(plan_params)
          create_plan(plan_params.merge(name: "Other Plan", code: "other_plan"))
          create_subscription({external_customer_id: customer.external_id, external_id: "sub_notified", plan_code: "notified_plan"})
          create_subscription({external_customer_id: other_customer.external_id, external_id: "sub_other", plan_code: "other_plan"})
        end

        travel_to(DateTime.new(2023, 2, 1, 6)) { perform_billing }
        travel_to(DateTime.new(2023, 2, 2, 8))
      end

      # Each call must enqueue exactly one plan.updated, for this plan only, and flag only this plan's draft.
      shared_examples "a single plan.updated for the plan" do
        before do
          draft_invoice.update!(ready_to_be_refreshed: false)
          clear_enqueued_jobs
        end

        it "enqueues one plan.updated for the plan and flags only its draft invoice" do
          expect(draft_invoice).to be_draft
          expect(other_draft_invoice).to be_draft

          expect { independent_call }
            .to have_enqueued_job(SendWebhookJob).with("plan.updated", anything).exactly(:once)
            .and have_enqueued_job(SendWebhookJob).with("plan.updated", plan).exactly(:once)

          perform_enqueued_jobs(only: Plans::FlagDraftInvoicesForRefreshJob)

          expect(draft_invoice.reload.ready_to_be_refreshed).to be(true)
          expect(other_draft_invoice.reload.ready_to_be_refreshed).to be(false)
        end
      end

      context "when a charge is created" do
        subject(:independent_call) { create_plan_charge(plan, charge_params, perform_jobs: false) }

        it_behaves_like "a single plan.updated for the plan"
      end

      context "with an existing charge" do
        # The creation's jobs run and its webhooks are forgotten, so an example only sees the webhooks of its own call.
        before do
          create_plan_charge(plan, charge_params)
          webhooks_sent.clear
        end

        context "when the charge is updated" do
          subject(:independent_call) do
            update_plan_charge(plan, "notified_charge", {charge_model: "standard", properties: {amount: "20"}}, perform_jobs: false)
          end

          it_behaves_like "a single plan.updated for the plan"

          it "sends a plan.updated webhook rendering the updated charge" do
            update_plan_charge(plan, "notified_charge", {charge_model: "standard", properties: {amount: "20"}})

            charges = webhooks_sent.select { it[:webhook_type] == "plan.updated" }.sole.dig(:plan, :charges)
            expect(charges.map { it.slice("code", "properties") }).to eq([{"code" => "notified_charge", "properties" => {"amount" => "20"}}])
          end
        end

        context "when the charge is destroyed" do
          subject(:independent_call) { delete_plan_charge(plan, "notified_charge", perform_jobs: false) }

          it_behaves_like "a single plan.updated for the plan"

          it "sends a plan.updated webhook rendering the plan without the charge" do
            delete_plan_charge(plan, "notified_charge")

            expect(webhooks_sent.select { it[:webhook_type] == "plan.updated" }.sole.dig(:plan, :charges)).to eq([])
          end
        end

        context "when a filter is created" do
          subject(:independent_call) { create_plan_charge_filter(plan, "notified_charge", filter_params, perform_jobs: false) }

          it_behaves_like "a single plan.updated for the plan"
        end

        context "with an existing filter" do
          let(:filter_id) { plan.charges.find_by!(code: "notified_charge").filters.sole.id }

          before { create_plan_charge_filter(plan, "notified_charge", filter_params, perform_jobs: false) }

          context "when the filter is updated" do
            subject(:independent_call) do
              update_plan_charge_filter(plan, "notified_charge", filter_id, {properties: {amount: "6"}}, perform_jobs: false)
            end

            it_behaves_like "a single plan.updated for the plan"
          end

          context "when the filter is destroyed" do
            subject(:independent_call) { delete_plan_charge_filter(plan, "notified_charge", filter_id, perform_jobs: false) }

            it_behaves_like "a single plan.updated for the plan"
          end
        end
      end

      context "when a fixed charge is created" do
        subject(:independent_call) do
          post_with_token(organization, "/api/v1/plans/#{plan.code}/fixed_charges", {fixed_charge: fixed_charge_params})
        end

        it_behaves_like "a single plan.updated for the plan"
      end

      context "with an existing fixed charge" do
        before do
          post_with_token(organization, "/api/v1/plans/#{plan.code}/fixed_charges", {fixed_charge: fixed_charge_params})
        end

        context "when the fixed charge is updated" do
          subject(:independent_call) do
            put_with_token(organization, "/api/v1/plans/#{plan.code}/fixed_charges/notified_fixed_charge", {
              fixed_charge: {units: 2, properties: {amount: "10"}}
            })
          end

          it_behaves_like "a single plan.updated for the plan"
        end

        context "when the fixed charge is destroyed" do
          subject(:independent_call) do
            delete_with_token(organization, "/api/v1/plans/#{plan.code}/fixed_charges/notified_fixed_charge")
          end

          it_behaves_like "a single plan.updated for the plan"
        end
      end

      # A full plan update runs the same charge services internally: they must not add a webhook of their own.
      context "when the plan is updated with charges, filters and fixed charges" do
        subject(:independent_call) do
          update_plan(plan, {
            charges: [charge_params.merge(filters: [filter_params])],
            fixed_charges: [fixed_charge_params]
          }, perform_jobs: false)
        end

        it_behaves_like "a single plan.updated for the plan"
      end

      # Plan creation runs the same charge services internally: it sends plan.created and no plan.updated.
      context "when a plan is created with charges, filters and fixed charges" do
        let(:created_plan) { organization.plans.find_by!(code: "created_plan") }

        before { clear_enqueued_jobs }

        it "enqueues no plan.updated until a charge of the new plan is updated independently" do
          expect do
            create_plan(plan_params.merge(
              name: "Created Plan",
              code: "created_plan",
              charges: [charge_params.merge(filters: [filter_params])],
              fixed_charges: [fixed_charge_params]
            ), perform_jobs: false)
          end.to have_enqueued_job(SendWebhookJob).with("plan.created", anything).exactly(:once)
            .and not_have_enqueued_job(SendWebhookJob).with("plan.updated", anything)

          expect(created_plan.charges.sole.filters.count).to eq(1)
          expect(created_plan.fixed_charges.count).to eq(1)

          expect do
            update_plan_charge(created_plan, "notified_charge", {charge_model: "standard", properties: {amount: "20"}}, perform_jobs: false)
          end.to have_enqueued_job(SendWebhookJob).with("plan.updated", anything).exactly(:once)
            .and have_enqueued_job(SendWebhookJob).with("plan.updated", created_plan).exactly(:once)
        end
      end

      # Subscription-level overrides run the plan-level filter services internally on the override plan: they stay silent.
      context "when a subscription overrides a charge filter of the plan" do
        let(:subscription) { organization.subscriptions.find_by!(external_id: "sub_notified") }
        let(:filter_id) { plan.charges.find_by!(code: "notified_charge").filters.sole.id }
        let(:eu_filter_params) { {invoice_display_name: "EU", properties: {amount: "8"}, values: {region: ["eu"]}} }

        before do
          create_plan_charge(plan, charge_params, perform_jobs: false)
          create_plan_charge_filter(plan, "notified_charge", filter_params, perform_jobs: false)
          clear_enqueued_jobs
        end

        it "notifies the plan-level filter write and none of the subscription-level ones" do
          expect do
            update_plan_charge_filter(plan, "notified_charge", filter_id, {properties: {amount: "6"}}, perform_jobs: false)
          end.to have_enqueued_job(SendWebhookJob).with("plan.updated", plan).exactly(:once)

          expect do
            update_subscription_charge_filter(subscription, "notified_charge", filter_id, {properties: {amount: "7"}}, perform_jobs: false)
            create_subscription_charge_filter(subscription, "notified_charge", eu_filter_params, perform_jobs: false)

            override_filter = subscription.reload.plan.charges.find_by!(code: "notified_charge").filters.find_by!(invoice_display_name: "EU")
            delete_subscription_charge_filter(subscription, "notified_charge", override_filter.id, perform_jobs: false)
          end.not_to have_enqueued_job(SendWebhookJob).with("plan.updated", anything)

          expect(subscription.reload.plan.parent_id).to eq(plan.id)
        end
      end
    end
  end

  describe "Subscription level: updating charges and filters with overrides" do
    let(:base_plan) do
      create(:plan, organization:, name: "Base Plan", code: "base_plan", amount_cents: 10_000)
    end
    let(:charge) do
      create(:standard_charge, plan: base_plan, billable_metric:, code: "base_charge", properties: {"amount" => "10"})
    end
    let(:charge_filter) do
      create(:charge_filter, charge:, organization:, invoice_display_name: "Base Filter", properties: {"amount" => "5"}).tap do |filter|
        create(:charge_filter_value, charge_filter: filter, billable_metric_filter: region_bm_filter, values: ["us"], organization:)
      end
    end

    before do
      charge
      charge_filter
    end

    it "produces the same override structure whether updating subscription all-at-once or via independent endpoints" do
      # Create two subscriptions on the same base plan
      create_subscription({
        external_customer_id: customer.external_id,
        external_id: "sub_all_at_once",
        plan_code: base_plan.code
      })
      sub_all_at_once = organization.subscriptions.find_by(external_id: "sub_all_at_once")

      create_subscription({
        external_customer_id: customer.external_id,
        external_id: "sub_independent",
        plan_code: base_plan.code
      })
      sub_independent = organization.subscriptions.find_by(external_id: "sub_independent")

      # Both should be on the base plan initially
      expect(sub_all_at_once.plan_id).to eq(base_plan.id)
      expect(sub_independent.plan_id).to eq(base_plan.id)

      # === APPROACH 1: Update subscription with charges all-at-once ===
      update_subscription(sub_all_at_once, {
        plan_overrides: {
          charges: [
            {
              id: charge.id,
              invoice_display_name: "Overridden Charge",
              properties: {amount: "50"},
              filters: [
                {
                  invoice_display_name: "Overridden Filter",
                  properties: {amount: "25"},
                  values: {region: ["us"]}
                },
                {
                  invoice_display_name: "New Sub Filter",
                  properties: {amount: "35"},
                  values: {region: ["eu"]}
                }
              ]
            }
          ]
        }
      })

      sub_all_at_once.reload

      # === APPROACH 2: Update subscription via independent endpoints ===
      update_subscription_charge(sub_independent, charge.code, {
        invoice_display_name: "Overridden Charge",
        properties: {amount: "50"},
        filters: [
          {
            invoice_display_name: "Overridden Filter",
            properties: {amount: "25"},
            values: {region: ["us"]}
          }
        ]
      })

      sub_independent.reload

      # Add new filter independently
      create_subscription_charge_filter(sub_independent, charge.code, {
        invoice_display_name: "New Sub Filter",
        properties: {amount: "35"},
        values: {region: ["eu"]}
      })

      sub_independent.reload

      # === COMPARE OVERRIDE STRUCTURES ===
      # Both subscriptions should now have plan overrides
      expect(sub_all_at_once.plan.parent_id).to eq(base_plan.id)
      expect(sub_independent.plan.parent_id).to eq(base_plan.id)

      # Get the overridden charges
      charge_override_1 = sub_all_at_once.plan.charges.find_by(code: charge.code)
      charge_override_2 = sub_independent.plan.charges.find_by(code: charge.code)

      # Both charge overrides should point to the same parent
      expect(charge_override_1.parent_id).to eq(charge.id)
      expect(charge_override_2.parent_id).to eq(charge.id)

      # Both should have the same overridden properties
      expect(charge_override_1.invoice_display_name).to eq(charge_override_2.invoice_display_name)
      expect(charge_override_1.properties).to eq(charge_override_2.properties)

      # Both should have the same number of filters
      expect(charge_override_1.filters.count).to eq(charge_override_2.filters.count)

      # Compare filters by invoice_display_name
      ["Overridden Filter", "New Sub Filter"].each do |filter_name|
        filter_1 = charge_override_1.filters.find_by(invoice_display_name: filter_name)
        filter_2 = charge_override_2.filters.find_by(invoice_display_name: filter_name)

        expect(filter_1).to be_present, "Filter '#{filter_name}' not found in subscription 1"
        expect(filter_2).to be_present, "Filter '#{filter_name}' not found in subscription 2"
        expect(filter_1.properties).to eq(filter_2.properties)
        expect(filter_1.to_h).to eq(filter_2.to_h)
      end

      # Original charge and filter should remain unchanged
      charge.reload
      charge_filter.reload
      expect(charge.properties["amount"]).to eq("10")
      expect(charge_filter.properties["amount"]).to eq("5")
    end

    it "allows updating and deleting subscription filters independently" do
      create_subscription({
        external_customer_id: customer.external_id,
        external_id: "sub_filter_ops",
        plan_code: base_plan.code
      })
      sub = organization.subscriptions.find_by(external_id: "sub_filter_ops")

      # Update filter via subscription endpoint (creates override)
      update_subscription_charge_filter(sub, charge.code, charge_filter.id, {
        invoice_display_name: "Updated Sub Filter",
        properties: {amount: "99"}
      })

      sub.reload

      # Should have created plan and charge override
      expect(sub.plan.parent_id).to eq(base_plan.id)
      charge_override = sub.plan.charges.find_by(code: charge.code)
      expect(charge_override.parent_id).to eq(charge.id)

      # Filter should be updated on the override
      filter_override = charge_override.filters.first
      expect(filter_override.invoice_display_name).to eq("Updated Sub Filter")
      expect(filter_override.properties["amount"]).to eq("99")

      # Original filter should be unchanged
      charge_filter.reload
      expect(charge_filter.invoice_display_name).to eq("Base Filter")
      expect(charge_filter.properties["amount"]).to eq("5")

      # Add a new filter
      create_subscription_charge_filter(sub, charge.code, {
        invoice_display_name: "Additional Filter",
        properties: {amount: "77"},
        values: {region: ["asia"]}
      })

      charge_override.reload
      expect(charge_override.filters.count).to eq(2)

      # Delete the additional filter
      additional_filter = charge_override.filters.find_by(invoice_display_name: "Additional Filter")
      delete_subscription_charge_filter(sub, charge.code, additional_filter.id)

      charge_override.reload
      expect(charge_override.filters.count).to eq(1)
      expect(charge_override.filters.first.invoice_display_name).to eq("Updated Sub Filter")
    end

    it "deleting a filter from parent creates override and soft-deletes the copied filter" do
      create_subscription({
        external_customer_id: customer.external_id,
        external_id: "sub_delete_parent",
        plan_code: base_plan.code
      })
      sub = organization.subscriptions.find_by(external_id: "sub_delete_parent")

      # Delete the parent's filter via subscription endpoint
      delete_subscription_charge_filter(sub, charge.code, charge_filter.id)

      sub.reload

      # Should have created override chain
      expect(sub.plan.parent_id).to eq(base_plan.id)
      charge_override = sub.plan.charges.find_by(code: charge.code)
      expect(charge_override.parent_id).to eq(charge.id)

      # The override should have a soft-deleted filter (copied then deleted)
      expect(charge_override.filters.count).to eq(0)
      expect(ChargeFilter.unscoped.where(charge_id: charge_override.id).count).to eq(1)
      deleted_filter = ChargeFilter.unscoped.find_by(charge_id: charge_override.id)
      expect(deleted_filter.deleted_at).to be_present

      # Parent filter should remain unchanged
      charge_filter.reload
      expect(charge_filter.deleted_at).to be_nil
      expect(charge_filter.invoice_display_name).to eq("Base Filter")
    end
  end
end
