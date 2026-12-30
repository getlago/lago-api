# frozen_string_literal: true

require "rails_helper"

# Without the multi_connection flag, connections cannot be sent and invoices are issued as before:
# no invoice connections, no invoice split by connections, even for records that kept overrides
# from a time the flag was enabled.
describe "Connections with multi_connection disabled" do
  include_context "with billing object REST helpers"

  let(:organization) { create(:organization, webhook_url: false, email_settings: []) }
  let(:customer) { create(:customer, organization:, external_id: "cust_single") }

  let(:stripe) { create(:stripe_customer, customer:, code: "stripe_us", is_default: true) }
  let(:gocardless) { create(:gocardless_customer, customer:, code: "gocardless_eu") }
  let(:netsuite) do
    create(:netsuite_customer, customer:, integration: create(:netsuite_integration, organization:), code: "netsuite_main", is_default: true)
  end

  let(:plan) { create(:plan, organization:, code: "monthly", interval: "monthly", amount_cents: 1_000, pay_in_advance: false) }
  let(:premium_plan) { create(:plan, organization:, code: "premium", interval: "monthly", amount_cents: 5_000, pay_in_advance: false) }
  let(:advance_plan) { create(:plan, organization:, code: "advance", interval: "monthly", amount_cents: 2_000, pay_in_advance: true) }
  let(:add_on) { create(:add_on, organization:, code: "setup", amount_cents: 3_000) }

  before do
    stripe
    gocardless
    netsuite
  end

  # An override saved while the flag was enabled.
  def leftover_override(owner, connection)
    create(:billing_object_connection, owner:, organization:, category: "payment", behavior: "specific", payment_provider_customer: connection)
  end

  def expect_feature_unavailable
    expect(response).to have_http_status(:forbidden)
    expect(json[:code]).to eq("feature_unavailable")
  end

  it "refuses connections on every REST write path" do
    connections = {payment: {code: "gocardless_eu"}}

    expect { subscribe(external_id: "sub_refused", connections:, raise_on_error: false) }
      .to not_change(Subscription, :count)
      .and not_change(BillingObjectConnection, :count)
    expect_feature_unavailable

    subscription = Subscription.find(subscribe(external_id: "sub_1")[:subscription][:lago_id])
    update_subscription(subscription, {connections:}, raise_on_error: false)
    expect_feature_unavailable

    expect {
      api_call(raise_on_error: false) do
        post_with_token(organization, "/api/v1/invoices", {
          invoice: {external_customer_id: customer.external_id, currency: "EUR", fees: [{add_on_code: add_on.code, units: 1}], connections:}
        })
      end
    }.not_to change(Invoice, :count)
    expect_feature_unavailable

    expect { create_wallet(wallet_params(connections:), raise_on_error: false) }.not_to change(Wallet, :count)
    expect_feature_unavailable

    wallet = create_wallet(wallet_params, as: :model)
    update_wallet(wallet, {connections:}, raise_on_error: false)
    expect_feature_unavailable

    expect { top_up(wallet, paid_credits: "5", connections:, raise_on_error: false) }
      .to not_change(WalletTransaction, :count)
      .and not_change(Invoice, :count)
    expect_feature_unavailable

    expect(BillingObjectConnection.count).to eq(0)
  end

  it "refuses connections on the invoice preview", :premium do
    api_call(raise_on_error: false) do
      post_with_token(organization, "/api/v1/invoices/preview", {
        customer: {external_id: customer.external_id}, plan_code: plan.code, connections: {payment: {code: "gocardless_eu"}}
      })
    end
    expect_feature_unavailable

    result = api_call do
      post_with_token(organization, "/api/v1/invoices/preview", {customer: {external_id: customer.external_id}, plan_code: plan.code})
    end
    expect(result[:invoice][:subscriptions].sole[:plan_code]).to eq("monthly")
  end

  it "accepts empty connections as main does, since nothing is requested" do
    subscribe(external_id: "sub_1", connections: {})

    expect(response).to have_http_status(:ok)
    expect(BillingObjectConnection.count).to eq(0)
  end

  it "bills subscriptions together without invoice connections, even with leftover overrides" do
    travel_to(Time.zone.parse("2024-01-01T10:00:00")) do
      subscribe(external_id: "sub_default")
      subscribe(external_id: "sub_overridden")
      leftover_override(Subscription.find_by!(external_id: "sub_overridden"), gocardless)
    end

    travel_to(Time.zone.parse("2024-02-01T10:00:00")) do
      expect { perform_billing }.to change(Invoice, :count).by(1)

      invoice = customer.invoices.sole
      expect(invoice.subscriptions.map(&:external_id)).to match_array(%w[sub_default sub_overridden])
      expect(invoice.fees_amount_cents).to eq(2_000)
      expect(invoice).to be_finalized
      expect(invoice.invoice_connections).to be_empty
    end
  end

  it "issues every kind of invoice without invoice connections" do
    travel_to(Time.zone.parse("2024-01-01T10:00:00")) do
      # Pay-in-advance subscription invoice.
      subscribe(external_id: "sub_advance", plan_code: advance_plan.code)
      leftover_override(Subscription.find_by!(external_id: "sub_advance"), gocardless)

      # One-off invoice.
      create_one_off_invoice(customer, [add_on])

      # Paid credits invoice, from a wallet that kept an override.
      wallet = create_wallet(wallet_params, as: :model)
      leftover_override(wallet, gocardless)
      top_up(wallet, paid_credits: "5")
    end

    travel_to(Time.zone.parse("2024-01-16T10:00:00")) do
      # Termination invoice of an arrears subscription.
      subscribe(external_id: "sub_arrears")
      terminate_subscription(Subscription.find_by!(external_id: "sub_arrears"))
    end

    expect(customer.invoices.group(:invoice_type).count).to eq("subscription" => 2, "one_off" => 1, "credit" => 1)
    expect(InvoiceConnection.count).to eq(0)
  end

  it "upgrades a subscription with leftover overrides and bills it without invoice connections" do
    travel_to(Time.zone.parse("2024-01-01T10:00:00")) do
      subscribe(external_id: "sub_1")
      leftover_override(Subscription.find_by!(external_id: "sub_1"), gocardless)
    end

    travel_to(Time.zone.parse("2024-01-16T10:00:00")) do
      subscribe(external_id: "sub_1", plan_code: premium_plan.code)

      expect(customer.subscriptions.active.sole.plan).to eq(premium_plan)
      expect(customer.subscriptions.terminated.sole.invoices.count).to eq(1)
    end

    travel_to(Time.zone.parse("2024-02-01T10:00:00")) do
      perform_billing

      expect(customer.subscriptions.active.sole.invoices.count).to eq(1)
      expect(InvoiceConnection.count).to eq(0)
    end
  end

  it "keeps topping up a wallet from a rule with leftover overrides, without connections", :premium do
    wallet = nil

    travel_to(Time.zone.parse("2024-01-10T10:00:00")) do
      wallet = create_wallet(wallet_params(recurring_transaction_rules: [interval_rule]), as: :model)
      leftover_override(wallet.recurring_transaction_rules.sole, gocardless)
    end

    travel_to(Time.zone.parse("2024-02-10T10:00:00")) do
      expect { clock_job { Clock::CreateIntervalWalletTransactionsJob.perform_later } }
        .to change { wallet.wallet_transactions.count }.by(1)

      transaction = wallet.wallet_transactions.sole
      expect(transaction.billing_object_connections).to be_empty
      expect(transaction.reload.invoice.invoice_connections).to be_empty
    end
  end

  describe "threshold top-ups", :premium, transaction: false do
    let(:usage_plan) { create(:plan, organization:, interval: "monthly", amount_cents: 0, pay_in_advance: false) }
    let(:metric) { create(:billable_metric, organization:, field_name: "total", aggregation_type: "sum_agg") }
    let(:threshold_rule) { {trigger: "threshold", threshold_credits: "5", paid_credits: "20", granted_credits: "0"} }

    before { create(:standard_charge, plan: usage_plan, billable_metric: metric, properties: {"amount" => "1"}) }

    it "keeps topping up a wallet from a threshold rule with leftover overrides, without connections" do
      wallet = create_wallet(wallet_params(granted_credits: "10", recurring_transaction_rules: [threshold_rule]), as: :model)
      leftover_override(wallet.recurring_transaction_rules.sole, gocardless)

      subscribe(external_id: "sub_1", plan_code: usage_plan.code)
      # 6 credits of usage drop the ongoing balance from 10 to 4, below the threshold of 5.
      create_event({code: metric.code, external_subscription_id: "sub_1", properties: {total: 6}})
      perform_usage_update
      recalculate_wallet_balances

      transaction = wallet.wallet_transactions.where(source: "threshold").sole
      expect(transaction.billing_object_connections).to be_empty
      expect(transaction.invoice.invoice_connections).to be_empty
    end
  end

  it "starts snapshotting invoice connections once the flag is enabled" do
    subscription = nil

    travel_to(Time.zone.parse("2024-01-01T10:00:00")) do
      subscribe(external_id: "sub_1")
      subscription = Subscription.find_by!(external_id: "sub_1")
    end

    travel_to(Time.zone.parse("2024-02-01T10:00:00")) do
      perform_billing
      expect(subscription.invoices.sole.invoice_connections).to be_empty
    end

    organization.enable_feature_flag!(:multi_connection)

    travel_to(Time.zone.parse("2024-03-01T10:00:00")) do
      perform_billing

      invoices = subscription.invoices.order(:created_at)
      expect(invoices.first.invoice_connections).to be_empty
      expect(invoices.last.invoice_connections.to_h { [it.category, it.connection] }).to eq("payment" => stripe, "accounting" => netsuite)
    end
  end

  it "refuses recurring transaction rule connections on create and update", :premium do
    expect { create_wallet(wallet_params(recurring_transaction_rules: [interval_rule(connections: {crm: {behavior: "skip"}})]), raise_on_error: false) }
      .not_to change(Wallet, :count)
    expect_feature_unavailable

    wallet = create_wallet(wallet_params(recurring_transaction_rules: [interval_rule]), as: :model)
    rule_id = wallet.recurring_transaction_rules.sole.id

    update_wallet(
      wallet,
      {recurring_transaction_rules: [interval_rule(lago_id: rule_id, connections: {crm: {behavior: "skip"}})]},
      raise_on_error: false
    )
    expect_feature_unavailable
    expect(BillingObjectConnection.count).to eq(0)
  end

  describe "through GraphQL" do
    include_context "with connections GraphQL mutations"

    def one_off_input(connections: nil)
      {
        customerId: customer.id,
        currency: "EUR",
        fees: [{addOnId: add_on.id, units: 1, unitAmountCents: 3_000, fromDatetime: Time.current.iso8601, toDatetime: Time.current.iso8601}],
        connections:
      }.compact
    end

    it "refuses connections on every mutation and issues invoices without invoice connections" do
      result = create_subscription_mutation(
        customerId: customer.id, planId: plan.id, externalId: "sub_1", billingTime: "calendar", connections: {payment: {code: "gocardless_eu"}}
      )
      expect(result["errors"].sole["extensions"]["code"]).to eq("feature_unavailable")

      subscription_id = create_subscription_mutation(customerId: customer.id, planId: plan.id, externalId: "sub_1", billingTime: "calendar")["data"]["createSubscription"]["id"]
      result = update_subscription_mutation(id: subscription_id, connections: {payment: {code: "gocardless_eu"}})
      expect(result["errors"].sole["extensions"]["code"]).to eq("feature_unavailable")

      result = create_invoice_mutation(one_off_input(connections: {payment: {code: "gocardless_eu"}}))
      expect(result["errors"].sole["extensions"]["code"]).to eq("feature_unavailable")

      wallet_input = {customerId: customer.id, name: "Credits", code: "credits", currency: "EUR", rateAmount: "1", priority: 50}
      result = create_wallet_mutation(wallet_input.merge(connections: {payment: {code: "gocardless_eu"}}))
      expect(result["errors"].sole["extensions"]["code"]).to eq("feature_unavailable")

      wallet_id = create_wallet_mutation(wallet_input)["data"]["createCustomerWallet"]["id"]
      result = update_wallet_mutation(id: wallet_id, priority: 50, connections: {payment: {code: "gocardless_eu"}})
      expect(result["errors"].sole["extensions"]["code"]).to eq("feature_unavailable")

      result = create_wallet_transaction_mutation(walletId: wallet_id, paidCredits: "5", connections: {payment: {code: "gocardless_eu"}})
      expect(result["errors"].sole["extensions"]["code"]).to eq("feature_unavailable")

      expect(BillingObjectConnection.count).to eq(0)

      invoice_id = create_invoice_mutation(one_off_input)["data"]["createInvoice"]["id"]
      expect(Invoice.find(invoice_id).invoice_connections).to be_empty
    end

    it "refuses recurring transaction rule connections on wallet create and update", :premium do
      wallet_input = {customerId: customer.id, name: "Credits", code: "credits", currency: "EUR", rateAmount: "1", priority: 50}
      rule = {trigger: "interval", interval: "monthly", paidCredits: "10", grantedCredits: "0"}
      rule_with_connections = rule.merge(connections: {crm: {behavior: "skip"}})

      result = create_wallet_mutation(wallet_input.merge(recurringTransactionRules: [rule_with_connections]))
      expect(result["errors"].sole["extensions"]["code"]).to eq("feature_unavailable")
      expect(Wallet.count).to eq(0)

      wallet_data = create_wallet_mutation(wallet_input.merge(recurringTransactionRules: [rule]))["data"]["createCustomerWallet"]
      rule_id = wallet_data["recurringTransactionRules"].sole["lagoId"]

      result = update_wallet_mutation(
        id: wallet_data["id"], priority: 50, recurringTransactionRules: [rule_with_connections.merge(lagoId: rule_id)]
      )
      expect(result["errors"].sole["extensions"]["code"]).to eq("feature_unavailable")
      expect(BillingObjectConnection.count).to eq(0)
    end
  end
end
