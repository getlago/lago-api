# frozen_string_literal: true

require "rails_helper"

# The connections snapshotted on subscription, contract and credit invoices (invoice_connections) when they are created.
describe "Invoice connection snapshots with multi_connection enabled" do
  include_context "with multi connection customer"
  include_context "with billing object REST helpers"
  include_context "with connections GraphQL mutations"

  let(:plan) { create(:plan, organization:, code: "monthly", interval: "monthly", amount_cents: 1_000, pay_in_advance: false) }
  let(:premium_plan) { create(:plan, organization:, code: "premium", interval: "monthly", amount_cents: 5_000, pay_in_advance: false) }
  let(:basic_plan) { create(:plan, organization:, code: "basic", interval: "monthly", amount_cents: 500, pay_in_advance: false) }
  let(:advance_plan) { create(:plan, organization:, code: "advance", interval: "monthly", amount_cents: 2_000, pay_in_advance: true) }

  def run_interval_top_ups
    clock_job { Clock::CreateIntervalWalletTransactionsJob.perform_later }
  end

  def latest_credit_invoice
    customer.invoices.credit.order(:created_at).last
  end

  describe "subscription invoices" do
    it "snapshots the connections in effect when each invoice is created" do
      subscription = nil

      travel_to(Time.zone.parse("2024-01-01T10:00:00")) do
        subscribe(external_id: "sub_1", connections: {payment: {code: "gocardless_eu"}, accounting: {behavior: "skip"}})
        subscription = Subscription.find_by!(external_id: "sub_1")
      end

      february_invoice = nil
      travel_to(Time.zone.parse("2024-02-01T10:00:00")) do
        expect { perform_billing }.to change(Invoice, :count).by(1)

        february_invoice = subscription.invoices.sole
        # Payment pinned, accounting skipped, CRM inherited from the customer, no tax connection at all.
        expect(snapshot(february_invoice)).to eq("payment" => gocardless, "crm" => salesforce)
      end

      travel_to(Time.zone.parse("2024-02-10T10:00:00")) do
        update_subscription(subscription, {connections: {accounting: {code: "xero_eu"}, crm: {behavior: "skip"}}})
        set_default_payment_connection(gocardless)
      end

      travel_to(Time.zone.parse("2024-03-01T10:00:00")) do
        expect { perform_billing }.to change(Invoice, :count).by(1)

        march_invoice = subscription.invoices.order(:created_at).last
        expect(snapshot(march_invoice)).to eq("payment" => gocardless, "accounting" => xero)

        # Snapshots already taken are not touched by later changes.
        expect(snapshot(february_invoice.reload)).to eq("payment" => gocardless, "crm" => salesforce)
      end
    end

    it "snapshots the customer defaults for a subscription without overrides, as they are when billing" do
      subscription = nil

      travel_to(Time.zone.parse("2024-01-01T10:00:00")) do
        subscribe(external_id: "sub_1")
        subscription = Subscription.find_by!(external_id: "sub_1")

        set_default_payment_connection(gocardless)
      end

      travel_to(Time.zone.parse("2024-02-01T10:00:00")) do
        perform_billing

        expect(snapshot(subscription.invoices.sole)).to eq("payment" => gocardless, "accounting" => netsuite, "crm" => salesforce)
      end
    end

    it "snapshots nothing for a customer without connections" do
      bare_customer = create(:customer, organization:, external_id: "cust_bare")

      travel_to(Time.zone.parse("2024-01-01T10:00:00")) do
        create_subscription({external_customer_id: bare_customer.external_id, external_id: "sub_bare", plan_code: plan.code, billing_time: "calendar"})
      end

      travel_to(Time.zone.parse("2024-02-01T10:00:00")) do
        perform_billing

        invoice = bare_customer.invoices.sole
        expect(invoice).to be_finalized
        expect(invoice.invoice_connections).to be_empty
      end
    end

    it "snapshots the requested connections on the invoice issued when a pay-in-advance subscription starts" do
      travel_to(Time.zone.parse("2024-01-01T10:00:00")) do
        subscribe(external_id: "sub_advance", plan_code: advance_plan.code, connections: {payment: {code: "gocardless_eu"}, crm: {behavior: "skip"}})

        invoice = Subscription.find_by!(external_id: "sub_advance").invoices.sole
        expect(invoice.fees_amount_cents).to eq(2_000)
        expect(snapshot(invoice)).to eq("payment" => gocardless, "accounting" => netsuite)
      end
    end

    it "snapshots the subscription connections on the termination invoice" do
      subscription = nil

      travel_to(Time.zone.parse("2024-01-01T10:00:00")) do
        subscribe(external_id: "sub_1", connections: {accounting: {code: "xero_eu"}})
        subscription = Subscription.find_by!(external_id: "sub_1")
      end

      travel_to(Time.zone.parse("2024-01-16T10:00:00")) do
        terminate_subscription(subscription)

        invoice = subscription.reload.invoices.sole
        expect(subscription).to be_terminated
        expect(invoice.invoice_subscriptions.sole).to be_subscription_terminating
        expect(snapshot(invoice)).to eq("payment" => stripe, "accounting" => xero, "crm" => salesforce)
      end
    end

    it "snapshots the subscription connections on a pay-in-advance charge invoice" do
      metric = create(:billable_metric, organization:, code: "api_calls", aggregation_type: "count_agg")
      create(:standard_charge, plan:, billable_metric: metric, pay_in_advance: true, invoiceable: true, properties: {amount: "10"})

      travel_to(Time.zone.parse("2024-01-01T10:00:00")) do
        subscribe(external_id: "sub_1", connections: {payment: {code: "gocardless_eu"}})
      end

      travel_to(Time.zone.parse("2024-01-05T10:00:00")) do
        expect { create_event({code: metric.code, external_subscription_id: "sub_1"}) }.to change(Invoice, :count).by(1)

        invoice = Invoice.order(:created_at).last
        expect(invoice.fees.sole).to have_attributes(fee_type: "charge", amount_cents: 1_000)
        expect(snapshot(invoice)).to eq("payment" => gocardless, "accounting" => netsuite, "crm" => salesforce)
      end
    end

    it "bills subscriptions together only when they resolve to the same connections" do
      travel_to(Time.zone.parse("2024-01-01T10:00:00")) do
        subscribe(external_id: "sub_default")
        # Pinned to the customer default: same connections as an inheriting subscription.
        subscribe(external_id: "sub_pinned_default", connections: {payment: {code: "stripe_us"}})
        subscribe(external_id: "sub_gocardless", connections: {payment: {code: "gocardless_eu"}})
        subscribe(external_id: "sub_xero", connections: {accounting: {code: "xero_eu"}})
        subscribe(external_id: "sub_no_crm", connections: {crm: {behavior: "skip"}})
      end

      travel_to(Time.zone.parse("2024-02-01T10:00:00")) do
        expect { perform_billing }.to change(Invoice, :count).by(4)

        invoices = customer.invoices.includes(:subscriptions, invoice_connections: [:payment_provider_customer, :integration_customer])
        grouped = invoices.to_h { |invoice| [invoice.subscriptions.map(&:external_id).sort, snapshot(invoice)] }

        expect(grouped).to eq(
          %w[sub_default sub_pinned_default] => {"payment" => stripe, "accounting" => netsuite, "crm" => salesforce},
          %w[sub_gocardless] => {"payment" => gocardless, "accounting" => netsuite, "crm" => salesforce},
          %w[sub_xero] => {"payment" => stripe, "accounting" => xero, "crm" => salesforce},
          %w[sub_no_crm] => {"payment" => stripe, "accounting" => netsuite}
        )
        expect(invoices.map(&:fees_amount_cents)).to contain_exactly(2_000, 1_000, 1_000, 1_000)
      end
    end
  end

  describe "pay-in-advance fixed charge invoices" do
    let(:add_on) { create(:add_on, organization:) }
    let(:fixed_charge) { create(:fixed_charge, plan:, add_on:, units: 10, properties: {amount: "10"}, prorated: false, pay_in_advance: true) }

    before { fixed_charge }

    it "snapshots the subscription connections when a units change is billed immediately" do
      travel_to(Time.zone.parse("2024-01-01T10:00:00")) do
        subscribe(external_id: "sub_1", connections: {payment: {code: "gocardless_eu"}, crm: {behavior: "skip"}})
      end

      travel_to(Time.zone.parse("2024-01-05T10:00:00")) do
        expect {
          update_plan(plan, {fixed_charges: [{id: fixed_charge.id, units: 15, apply_units_immediately: true, properties: {amount: "10"}}]})
        }.to change(Invoice, :count).by(1)

        invoice = customer.invoices.order(:created_at).last
        expect(invoice.fees.sole).to have_attributes(fee_type: "fixed_charge", amount_cents: 5_000) # (15 - 10) units * 10.00
        expect(snapshot(invoice)).to eq("payment" => gocardless, "accounting" => netsuite)
      end
    end
  end

  describe "progressive billing invoices", :premium, transaction: false do
    let(:metric) { create(:billable_metric, organization:, field_name: "total", aggregation_type: "sum_agg") }

    before do
      organization.update!(premium_integrations: ["progressive_billing"])
      create(:standard_charge, plan:, billable_metric: metric, properties: {"amount" => "1"})
      create(:usage_threshold, plan:, amount_cents: 20_000)
    end

    it "snapshots the subscription connections" do
      travel_to(Time.zone.parse("2024-01-01T10:00:00")) do
        subscribe(external_id: "sub_1", connections: {payment: {code: "gocardless_eu"}, crm: {behavior: "skip"}})
      end

      travel_to(Time.zone.parse("2024-01-05T10:00:00")) do
        ingest_event(Subscription.find_by!(external_id: "sub_1"), metric, 250)

        invoice = customer.invoices.sole
        expect(invoice).to be_progressive_billing
        expect(invoice.fees_amount_cents).to eq(25_000) # 250 units * 1.00
        expect(snapshot(invoice)).to eq("payment" => gocardless, "accounting" => netsuite)
      end
    end
  end

  describe "regrouped paid fees invoices", :premium, transaction: false do
    let(:metric) { create(:billable_metric, organization:, code: "calls", aggregation_type: "count_agg") }

    before do
      create(
        :standard_charge,
        plan:, billable_metric: metric, regroup_paid_fees: "invoice", pay_in_advance: true, invoiceable: false, properties: {amount: "10"}
      )
    end

    it "regroups the fees of each subscription on an invoice with its own connections" do
      travel_to(Time.zone.parse("2024-01-01T10:00:00")) do
        subscribe(external_id: "sub_1", connections: {payment: {code: "gocardless_eu"}})
        subscribe(external_id: "sub_2")
      end

      travel_to(Time.zone.parse("2024-01-05T10:00:00")) do
        create_event({code: "calls", external_subscription_id: "sub_1"})
        2.times { create_event({code: "calls", external_subscription_id: "sub_2"}) }
        Fee.charge.find_each { |fee| update_fee(fee.id, {payment_status: "succeeded"}) }
      end

      travel_to(Time.zone.parse("2024-02-01T10:00:00")) do
        perform_billing

        # 1 call for sub_1 and 2 calls for sub_2, at 10.00 each.
        invoices = customer.invoices.where(invoice_type: :advance_charges)
        expect(invoices.map { [it.fees_amount_cents, snapshot(it)] }).to contain_exactly(
          [1_000, {"payment" => gocardless, "accounting" => netsuite, "crm" => salesforce}],
          [2_000, {"payment" => stripe, "accounting" => netsuite, "crm" => salesforce}]
        )
      end
    end
  end

  describe "contract invoices" do
    let(:feature_flags) { %w[multi_connection product_catalog] }
    let(:customer) { create(:customer, organization:, external_id: "cust_multi", timezone: "UTC", currency: "EUR") }
    let(:catalog_plan) { create(:catalog_plan, organization:) }
    let(:rate_card) do
      create(:rate_card, organization:, product: create(:product, :fixed, organization:), currency: "EUR", billing_timing: "advance", proration: false)
    end

    before do
      stub_pdf_generation
      create(
        :rate_card_rate,
        organization:, rate_card:, effective_from: Time.zone.parse("2026-01-01T00:00:00"), rate_model: "standard",
        rate_properties: {"amount" => "10"}, billing_interval_count: 1, billing_interval_unit: "month"
      )
      create(:plan_rate_card, organization:, catalog_plan:, rate_card:, units: 5)
    end

    it "snapshots the customer defaults on the invoice issued when a contract billed in advance starts" do
      travel_to(Time.zone.parse("2026-01-15T10:00:00")) do
        api_call do
          post_with_token(organization, "/api/v2/contracts", {contract: {
            external_customer_id: customer.external_id, external_id: "contract_1", code: "initial",
            plan_code: catalog_plan.code, started_at: "2026-01-15T00:00:00Z"
          }})
        end

        invoice = customer.invoices.sole
        expect(invoice).to have_attributes(invoice_type: "contract", fees_amount_cents: 5_000) # 5 units * 10.00
        expect(snapshot(invoice)).to eq("payment" => stripe, "accounting" => netsuite, "crm" => salesforce)
      end
    end
  end

  describe "subscription invoices after a plan change" do
    it "bills both sides of an upgrade with the carried-over connections" do
      travel_to(Time.zone.parse("2024-01-01T10:00:00")) do
        subscribe(external_id: "sub_1", connections: {payment: {code: "gocardless_eu"}, crm: {behavior: "skip"}})
      end

      travel_to(Time.zone.parse("2024-01-16T10:00:00")) do
        subscribe(external_id: "sub_1", plan_code: premium_plan.code)

        # The upgrade bills the terminated subscription with its connections.
        expect(snapshot(customer.subscriptions.terminated.sole.invoices.sole)).to eq("payment" => gocardless, "accounting" => netsuite)
      end

      travel_to(Time.zone.parse("2024-02-01T10:00:00")) do
        perform_billing

        expect(snapshot(customer.subscriptions.active.sole.invoices.sole)).to eq("payment" => gocardless, "accounting" => netsuite)
      end
    end

    it "bills the upgraded subscription with the connections sent with the upgrade" do
      travel_to(Time.zone.parse("2024-01-01T10:00:00")) do
        subscribe(external_id: "sub_1", connections: {payment: {code: "gocardless_eu"}})
      end

      travel_to(Time.zone.parse("2024-01-16T10:00:00")) do
        subscribe(external_id: "sub_1", plan_code: premium_plan.code, connections: {accounting: {code: "xero_eu"}})
      end

      travel_to(Time.zone.parse("2024-02-01T10:00:00")) do
        perform_billing

        expect(snapshot(customer.subscriptions.active.sole.invoices.sole)).to eq("payment" => stripe, "accounting" => xero, "crm" => salesforce)
      end
    end

    it "snapshots the requested connections on the invoice of a pay-in-advance upgrade" do
      travel_to(Time.zone.parse("2024-01-01T10:00:00")) do
        subscribe(external_id: "sub_1", connections: {payment: {code: "gocardless_eu"}})
      end

      travel_to(Time.zone.parse("2024-01-16T10:00:00")) do
        subscribe(external_id: "sub_1", plan_code: advance_plan.code, connections: {accounting: {code: "xero_eu"}})

        new_subscription = customer.subscriptions.active.sole
        expect(new_subscription.plan).to eq(advance_plan)
        expect(snapshot(new_subscription.invoices.sole)).to eq("payment" => stripe, "accounting" => xero, "crm" => salesforce)
      end
    end

    it "bills the downgraded subscription with the carried-over connections once it starts" do
      travel_to(Time.zone.parse("2024-01-01T10:00:00")) do
        subscribe(external_id: "sub_1", connections: {payment: {code: "gocardless_eu"}})
      end

      travel_to(Time.zone.parse("2024-01-16T10:00:00")) do
        subscribe(external_id: "sub_1", plan_code: basic_plan.code)
      end

      travel_to(Time.zone.parse("2024-02-01T10:00:00")) do
        perform_billing

        expect(customer.subscriptions.active.sole.plan).to eq(basic_plan)
        expect(snapshot(customer.subscriptions.terminated.sole.invoices.sole)).to eq("payment" => gocardless, "accounting" => netsuite, "crm" => salesforce)
      end

      travel_to(Time.zone.parse("2024-03-01T10:00:00")) do
        perform_billing

        expect(snapshot(customer.subscriptions.active.sole.invoices.sole)).to eq("payment" => gocardless, "accounting" => netsuite, "crm" => salesforce)
      end
    end

    it "bills the downgraded subscription with the connections sent with the downgrade" do
      travel_to(Time.zone.parse("2024-01-01T10:00:00")) do
        subscribe(external_id: "sub_1", connections: {payment: {code: "gocardless_eu"}})
      end

      travel_to(Time.zone.parse("2024-01-16T10:00:00")) do
        subscribe(external_id: "sub_1", plan_code: basic_plan.code, connections: {crm: {behavior: "skip"}})
      end

      travel_to(Time.zone.parse("2024-02-01T10:00:00")) do
        perform_billing

        expect(snapshot(customer.subscriptions.terminated.sole.invoices.sole)).to eq("payment" => gocardless, "accounting" => netsuite, "crm" => salesforce)
      end

      travel_to(Time.zone.parse("2024-03-01T10:00:00")) do
        perform_billing

        expect(snapshot(customer.subscriptions.active.sole.invoices.sole)).to eq("payment" => stripe, "accounting" => netsuite)
      end
    end
  end

  describe "paid credits invoices" do
    it "snapshots the wallet connections on the invoices of its paid top-ups" do
      wallet = create_wallet(wallet_params(paid_credits: "10", connections: {payment: {code: "gocardless_eu"}, crm: {behavior: "skip"}}), as: :model)
      expect(snapshot(latest_credit_invoice)).to eq("payment" => gocardless, "accounting" => netsuite)

      # A top-up without connections of its own follows the wallet.
      top_up(wallet, paid_credits: "5")
      expect(customer.invoices.credit.count).to eq(2)
      expect(snapshot(latest_credit_invoice)).to eq("payment" => gocardless, "accounting" => netsuite)
    end

    it "lets a top-up override the wallet connections category by category" do
      wallet = create_wallet(wallet_params(connections: {payment: {code: "gocardless_eu"}}), as: :model)

      json = top_up(wallet, paid_credits: "5", connections: {accounting: {code: "xero_eu"}, crm: {behavior: "skip"}})

      # Payment comes from the wallet, accounting from the top-up, CRM is skipped by the top-up.
      transaction = WalletTransaction.find(json[:wallet_transactions].sole[:lago_id])
      expect(snapshot(transaction.invoice)).to eq("payment" => gocardless, "accounting" => xero)
    end

    it "applies updated wallet connections to later top-ups only" do
      wallet = create_wallet(wallet_params(paid_credits: "10", connections: {payment: {code: "gocardless_eu"}}), as: :model)
      first_invoice = latest_credit_invoice

      update_wallet(wallet, {connections: {payment: {behavior: "inherit"}, accounting: {code: "xero_eu"}}})
      top_up(wallet, paid_credits: "5")

      expect(snapshot(latest_credit_invoice)).to eq("payment" => stripe, "accounting" => xero, "crm" => salesforce)
      expect(snapshot(first_invoice.reload)).to eq("payment" => gocardless, "accounting" => netsuite, "crm" => salesforce)
    end

    # On a top-up rather than on a subscription, whose billing would call the tax provider.
    it "snapshots the tax connection, unless the top-up skips it" do
      anrok = create(:anrok_customer, customer:, integration: create(:anrok_integration, organization:), code: "anrok_main", is_default: true)
      wallet = create_wallet(wallet_params, as: :model)

      top_up(wallet, paid_credits: "5")
      expect(snapshot(latest_credit_invoice)).to eq("payment" => stripe, "tax" => anrok, "accounting" => netsuite, "crm" => salesforce)

      json = top_up(wallet, paid_credits: "6", connections: {tax: {behavior: "skip"}})
      invoice = WalletTransaction.find(json[:wallet_transactions].sole[:lago_id]).invoice
      expect(snapshot(invoice)).to eq("payment" => stripe, "accounting" => netsuite, "crm" => salesforce)
    end

    describe "interval top-ups", :premium do
      it "resolves each category from the rule, then the wallet, then the customer" do
        wallet = nil

        travel_to(Time.zone.parse("2024-01-10T10:00:00")) do
          wallet = create_wallet(
            wallet_params(
              connections: {accounting: {code: "xero_eu"}, crm: {behavior: "skip"}},
              recurring_transaction_rules: [interval_rule(connections: {payment: {code: "gocardless_eu"}, crm: {behavior: "inherit"}})]
            ),
            as: :model
          )
        end

        travel_to(Time.zone.parse("2024-02-10T10:00:00")) do
          expect { run_interval_top_ups }.to change { wallet.wallet_transactions.count }.by(1)

          transaction = wallet.wallet_transactions.sole
          expect(transaction.source).to eq("interval")
          expect(transaction.billing_object_connections.sole).to have_attributes(category: "payment", behavior: "specific", payment_provider_customer_id: gocardless.id)
          # Payment from the rule, accounting from the wallet, CRM skipped by the wallet (the rule's "inherit" stores nothing).
          expect(snapshot(transaction.reload.invoice)).to eq("payment" => gocardless, "accounting" => xero)
        end
      end

      it "copies a skipped category of the rule to its top-ups" do
        wallet = nil

        travel_to(Time.zone.parse("2024-01-10T10:00:00")) do
          wallet = create_wallet(wallet_params(recurring_transaction_rules: [interval_rule(connections: {crm: {behavior: "skip"}})]), as: :model)
        end

        travel_to(Time.zone.parse("2024-02-10T10:00:00")) do
          run_interval_top_ups

          transaction = wallet.wallet_transactions.sole
          expect(transaction.billing_object_connections.sole).to have_attributes(category: "crm", behavior: "skip")
          expect(snapshot(transaction.reload.invoice)).to eq("payment" => stripe, "accounting" => netsuite)
        end
      end

      it "follows later changes of the rule, the wallet and the customer defaults" do
        wallet = nil
        february_invoice = nil

        travel_to(Time.zone.parse("2024-01-10T10:00:00")) do
          wallet = create_wallet(wallet_params(recurring_transaction_rules: [interval_rule(connections: {crm: {behavior: "skip"}})]), as: :model)
        end

        travel_to(Time.zone.parse("2024-02-10T10:00:00")) do
          run_interval_top_ups
          february_invoice = wallet.wallet_transactions.sole.invoice
          expect(snapshot(february_invoice)).to eq("payment" => stripe, "accounting" => netsuite)
        end

        travel_to(Time.zone.parse("2024-02-20T10:00:00")) do
          rule = wallet.recurring_transaction_rules.sole
          update_wallet(wallet, {
            connections: {accounting: {code: "xero_eu"}},
            recurring_transaction_rules: [interval_rule(lago_id: rule.id, connections: {crm: {behavior: "inherit"}})]
          })
          set_default_payment_connection(gocardless)
        end

        travel_to(Time.zone.parse("2024-03-10T10:00:00")) do
          run_interval_top_ups

          march_transaction = wallet.wallet_transactions.order(:created_at).last
          expect(march_transaction.billing_object_connections).to be_empty
          expect(snapshot(march_transaction.invoice)).to eq("payment" => gocardless, "accounting" => xero, "crm" => salesforce)
          expect(snapshot(february_invoice.reload)).to eq("payment" => stripe, "accounting" => netsuite)
        end
      end

      it "falls back to the wallet when the rule's pinned payment connection was deleted" do
        wallet = nil

        travel_to(Time.zone.parse("2024-01-10T10:00:00")) do
          wallet = create_wallet(wallet_params(recurring_transaction_rules: [interval_rule(connections: {payment: {code: "gocardless_eu"}})]), as: :model)

          # Payment provider customers are soft deleted and keep their override rows.
          gocardless.update!(deleted_at: Time.current)
        end

        travel_to(Time.zone.parse("2024-02-10T10:00:00")) do
          run_interval_top_ups

          transaction = wallet.wallet_transactions.sole
          expect(transaction.billing_object_connections).to be_empty
          expect(snapshot(transaction.reload.invoice)).to eq("payment" => stripe, "accounting" => netsuite, "crm" => salesforce)
        end
      end

      it "does not apply the rule's connections to manual top-ups" do
        wallet = create_wallet(
          wallet_params(connections: {accounting: {code: "xero_eu"}}, recurring_transaction_rules: [interval_rule(connections: {crm: {behavior: "skip"}})]),
          as: :model
        )

        json = top_up(wallet, paid_credits: "5")

        transaction = WalletTransaction.find(json[:wallet_transactions].sole[:lago_id])
        expect(transaction.billing_object_connections).to be_empty
        expect(snapshot(transaction.reload.invoice)).to eq("payment" => stripe, "accounting" => xero, "crm" => salesforce)
      end
    end

    describe "threshold top-ups", :premium, transaction: false do
      let(:usage_plan) { create(:plan, organization:, interval: "monthly", amount_cents: 0, pay_in_advance: false) }
      let(:metric) { create(:billable_metric, organization:, field_name: "total", aggregation_type: "sum_agg") }

      before { create(:standard_charge, plan: usage_plan, billable_metric: metric, properties: {"amount" => "1"}) }

      def drop_balance_below_threshold
        create_subscription({external_customer_id: customer.external_id, external_id: "sub_1", plan_code: usage_plan.code})
        # 6 credits of usage drop the ongoing balance from 10 to 4, below the threshold of 5.
        create_event({code: metric.code, external_subscription_id: "sub_1", properties: {total: 6}})
        perform_usage_update
        recalculate_wallet_balances
      end

      def threshold_rule(**params)
        {trigger: "threshold", threshold_credits: "5", paid_credits: "20", granted_credits: "0"}.merge(params)
      end

      it "resolves each category from the rule, then the wallet, then the customer" do
        wallet = create_wallet(
          wallet_params(
            granted_credits: "10",
            connections: {accounting: {code: "xero_eu"}},
            recurring_transaction_rules: [threshold_rule(connections: {payment: {code: "gocardless_eu"}, crm: {behavior: "skip"}})]
          ),
          as: :model
        )

        drop_balance_below_threshold

        transaction = wallet.wallet_transactions.where(source: "threshold").sole
        expect(transaction.credit_amount).to eq(20)
        expect(transaction.billing_object_connections.map(&:category)).to match_array(%w[payment crm])
        expect(snapshot(transaction.reload.invoice)).to eq("payment" => gocardless, "accounting" => xero)
      end

      it "tops up with the wallet and customer connections when the rule has no overrides" do
        wallet = create_wallet(
          wallet_params(granted_credits: "10", connections: {crm: {behavior: "skip"}}, recurring_transaction_rules: [threshold_rule]),
          as: :model
        )

        drop_balance_below_threshold

        transaction = wallet.wallet_transactions.where(source: "threshold").sole
        expect(transaction.billing_object_connections).to be_empty
        expect(snapshot(transaction.reload.invoice)).to eq("payment" => stripe, "accounting" => netsuite)
      end
    end
  end

  describe "through GraphQL" do
    it "snapshots the subscription connections set through GraphQL" do
      subscription_id = nil

      travel_to(Time.zone.parse("2024-01-01T10:00:00")) do
        subscription_id = create_subscription_mutation(
          customerId: customer.id, planId: plan.id, externalId: "sub_1", billingTime: "calendar", connections: {payment: {code: "gocardless_eu"}}
        )["data"]["createSubscription"]["id"]

        update_subscription_mutation(id: subscription_id, connections: {payment: {behavior: "inherit"}, accounting: {code: "xero_eu"}})
      end

      travel_to(Time.zone.parse("2024-02-01T10:00:00")) do
        perform_billing

        expect(snapshot(Subscription.find(subscription_id).invoices.sole)).to eq("payment" => stripe, "accounting" => xero, "crm" => salesforce)
      end
    end

    it "snapshots the wallet and top-up connections set through GraphQL" do
      wallet_id = create_wallet_mutation(
        customerId: customer.id, name: "Credits", code: "credits", currency: "EUR", rateAmount: "1", priority: 50,
        connections: {payment: {code: "gocardless_eu"}}
      )["data"]["createCustomerWallet"]["id"]

      transaction_id = create_wallet_transaction_mutation(
        walletId: wallet_id, paidCredits: "5", connections: {accounting: {code: "xero_eu"}}
      )["data"]["createCustomerWalletTransaction"]["collection"].sole["id"]

      expect(snapshot(WalletTransaction.find(transaction_id).invoice)).to eq("payment" => gocardless, "accounting" => xero, "crm" => salesforce)
    end

    it "keeps the connections of a voided subscription invoice when regenerating it", :premium do
      travel_to(Time.zone.parse("2024-01-01T10:00:00")) do
        subscribe(external_id: "sub_1", plan_code: advance_plan.code, connections: {payment: {code: "gocardless_eu"}, crm: {behavior: "skip"}})
        subscription = Subscription.find_by!(external_id: "sub_1")
        invoice = subscription.invoices.sole
        void_invoice(invoice)
        update_subscription(subscription, {connections: {payment: {behavior: "inherit"}, crm: {behavior: "inherit"}}})

        result = regenerate_invoice_mutation(
          voidedInvoiceId: invoice.id, fees: [{id: invoice.fees.sole.id, subscriptionId: subscription.id, units: 1, unitAmountCents: 15}]
        )

        regenerated = Invoice.find(result["data"]["regenerateFromVoided"]["id"])
        expect(regenerated.voided_invoice_id).to eq(invoice.id)
        expect(snapshot(regenerated)).to eq("payment" => gocardless, "accounting" => netsuite)
      end
    end
  end
end
