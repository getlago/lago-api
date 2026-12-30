# frozen_string_literal: true

require "rails_helper"

# Managing the connection overrides (billing_object_connections) of subscriptions, wallets, wallet
# transactions and recurring transaction rules, and reading their routing back.
describe "Connections management with multi_connection enabled" do
  include_context "with multi connection customer"
  include_context "with billing object REST helpers"
  include_context "with connections GraphQL mutations"

  let(:plan) { create(:plan, organization:, code: "monthly", interval: "monthly", amount_cents: 1_000, pay_in_advance: false) }
  let(:premium_plan) { create(:plan, organization:, code: "premium", interval: "monthly", amount_cents: 5_000, pay_in_advance: false) }
  let(:basic_plan) { create(:plan, organization:, code: "basic", interval: "monthly", amount_cents: 500, pay_in_advance: false) }

  def fetch_subscription_json(external_id)
    api_call { get_with_token(organization, "/api/v1/subscriptions/#{external_id}") }[:subscription]
  end

  def rule_connections(json)
    json[:wallet][:recurring_transaction_rules].sole[:connections]
  end

  describe "subscriptions" do
    it "creates, reads, updates and clears the overrides through the REST API" do
      json = subscribe(external_id: "sub_1", connections: {payment: {code: "gocardless_eu"}, accounting: {behavior: "skip"}})

      expect(json[:subscription][:connections]).to eq(
        "payment" => {"behavior" => "specific", "code" => "gocardless_eu"},
        "tax" => {"behavior" => "inherit", "code" => nil},
        "accounting" => {"behavior" => "skip", "code" => nil},
        "crm" => {"behavior" => "inherit", "code" => "salesforce_main"}
      )

      subscription = Subscription.find_by!(external_id: "sub_1")
      expect(subscription.billing_object_connections).to contain_exactly(
        have_attributes(category: "payment", behavior: "specific", payment_provider_customer_id: gocardless.id, integration_customer_id: nil),
        have_attributes(category: "accounting", behavior: "skip", payment_provider_customer_id: nil, integration_customer_id: nil)
      )
      expect(fetch_subscription_json("sub_1")[:connections]).to eq(json[:subscription][:connections])

      # An omitted category keeps its stored choice.
      update_subscription(subscription, {connections: {accounting: {code: "xero_eu"}}})
      expect(fetch_subscription_json("sub_1")[:connections]).to include(
        "payment" => {"behavior" => "specific", "code" => "gocardless_eu"},
        "accounting" => {"behavior" => "specific", "code" => "xero_eu"}
      )

      # "inherit" removes the override, so the category falls back to the customer default.
      update_subscription(subscription, {connections: {payment: {behavior: "inherit"}}})
      expect(fetch_subscription_json("sub_1")[:connections][:payment]).to eq("behavior" => "inherit", "code" => "stripe_us")
      expect(subscription.billing_object_connections.reload.pluck(:category)).to eq(["accounting"])

      # A category can be skipped after being pinned.
      update_subscription(subscription, {connections: {accounting: {behavior: "skip"}}})
      expect(fetch_subscription_json("sub_1")[:connections][:accounting]).to eq("behavior" => "skip", "code" => nil)
      expect(subscription.billing_object_connections.reload.sole).to have_attributes(category: "accounting", behavior: "skip", integration_customer_id: nil)
    end

    it "follows the customer default for a category that inherits" do
      subscribe(external_id: "sub_1")
      expect(fetch_subscription_json("sub_1")[:connections][:payment]).to eq("behavior" => "inherit", "code" => "stripe_us")

      set_default_payment_connection(gocardless)

      expect(fetch_subscription_json("sub_1")[:connections][:payment]).to eq("behavior" => "inherit", "code" => "gocardless_eu")
    end

    it "falls back to the customer default when the pinned connection is removed" do
      subscribe(external_id: "sub_1", connections: {accounting: {code: "xero_eu"}})

      xero.destroy!

      expect(fetch_subscription_json("sub_1")[:connections][:accounting]).to eq("behavior" => "inherit", "code" => "netsuite_main")
      expect(BillingObjectConnection.where(owner_type: "Subscription")).to be_empty
    end

    it "removes the override when the pinned payment connection is destroyed" do
      subscribe(external_id: "sub_1", connections: {payment: {code: "gocardless_eu"}})

      destroy_payment_connection(gocardless)

      expect(BillingObjectConnection.count).to eq(0)
      expect(fetch_subscription_json("sub_1")[:connections][:payment]).to eq("behavior" => "inherit", "code" => "stripe_us")
    end

    it "refuses invalid connections without changing anything" do
      other_customer = create(:customer, organization:)
      create(:stripe_customer, customer: other_customer, code: "other_stripe")

      [
        [{payment: {code: "unknown"}}, "connection_not_found"],
        # A connection of another customer is not reachable, even within the organization.
        [{payment: {code: "other_stripe"}}, "connection_not_found"],
        # A payment code is not an accounting connection.
        [{accounting: {code: "stripe_us"}}, "connection_not_found"],
        [{payment: {behavior: "nonsense"}}, "invalid_connection_behavior"],
        [{payment: {code: "stripe_us", behavior: "skip"}}, "invalid_connection_choice"]
      ].each do |connections, error_code|
        expect { subscribe(external_id: SecureRandom.uuid, connections:, raise_on_error: false) }
          .to not_change(Subscription, :count)
          .and not_change(BillingObjectConnection, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:error_details][:connections]).to include(error_code)
      end

      subscription = Subscription.find_by!(external_id: subscribe(external_id: "sub_1")[:subscription][:external_id])

      expect { update_subscription(subscription, {connections: {payment: {code: "unknown"}}}, raise_on_error: false) }
        .not_to change(BillingObjectConnection, :count)
      expect(response).to have_http_status(:unprocessable_content)
      expect(json[:error_details][:connections]).to eq(["connection_not_found"])
    end

    it "lists the routing of every subscription" do
      subscribe(external_id: "sub_default")
      subscribe(external_id: "sub_routed", connections: {payment: {code: "gocardless_eu"}, crm: {behavior: "skip"}})

      json = api_call { get_with_token(organization, "/api/v1/subscriptions", {external_customer_id: customer.external_id}) }

      expect(json[:subscriptions].to_h { [it[:external_id], it[:connections]] }).to eq(
        "sub_default" => {
          "payment" => {"behavior" => "inherit", "code" => "stripe_us"},
          "tax" => {"behavior" => "inherit", "code" => nil},
          "accounting" => {"behavior" => "inherit", "code" => "netsuite_main"},
          "crm" => {"behavior" => "inherit", "code" => "salesforce_main"}
        },
        "sub_routed" => {
          "payment" => {"behavior" => "specific", "code" => "gocardless_eu"},
          "tax" => {"behavior" => "inherit", "code" => nil},
          "accounting" => {"behavior" => "inherit", "code" => "netsuite_main"},
          "crm" => {"behavior" => "skip", "code" => nil}
        }
      )
    end

    describe "plan changes" do
      it "carries the overrides over to the upgraded subscription" do
        travel_to(Time.zone.parse("2024-01-01T10:00:00")) do
          subscribe(external_id: "sub_1", connections: {payment: {code: "gocardless_eu"}, crm: {behavior: "skip"}})
        end

        travel_to(Time.zone.parse("2024-01-16T10:00:00")) do
          json = subscribe(external_id: "sub_1", plan_code: premium_plan.code)

          expect(json[:subscription][:plan_code]).to eq("premium")
          expect(json[:subscription][:connections]).to include(
            "payment" => {"behavior" => "specific", "code" => "gocardless_eu"},
            "crm" => {"behavior" => "skip", "code" => nil}
          )

          new_subscription = customer.subscriptions.active.sole
          expect(new_subscription.billing_object_connections.map { [it.category, it.behavior] })
            .to match_array([%w[payment specific], %w[crm skip]])
          # The previous subscription keeps its own overrides.
          expect(customer.subscriptions.terminated.sole.billing_object_connections.count).to eq(2)
        end
      end

      it "replaces the overrides with the ones sent with the upgrade" do
        travel_to(Time.zone.parse("2024-01-01T10:00:00")) do
          subscribe(external_id: "sub_1", connections: {payment: {code: "gocardless_eu"}})
        end

        travel_to(Time.zone.parse("2024-01-16T10:00:00")) do
          json = subscribe(external_id: "sub_1", plan_code: premium_plan.code, connections: {accounting: {code: "xero_eu"}})

          # The payment override is not carried over: the sent connections replace all of them.
          expect(json[:subscription][:connections]).to include(
            "payment" => {"behavior" => "inherit", "code" => "stripe_us"},
            "accounting" => {"behavior" => "specific", "code" => "xero_eu"}
          )
          expect(customer.subscriptions.active.sole.billing_object_connections.sole).to have_attributes(category: "accounting")
        end
      end

      it "carries the overrides over to the pending downgraded subscription" do
        travel_to(Time.zone.parse("2024-01-01T10:00:00")) do
          subscribe(external_id: "sub_1", connections: {payment: {code: "gocardless_eu"}})
        end

        travel_to(Time.zone.parse("2024-01-16T10:00:00")) do
          subscribe(external_id: "sub_1", plan_code: basic_plan.code)

          pending_subscription = customer.subscriptions.pending.sole
          expect(pending_subscription.plan).to eq(basic_plan)
          expect(pending_subscription.billing_object_connections.sole)
            .to have_attributes(category: "payment", behavior: "specific", payment_provider_customer_id: gocardless.id)
        end
      end

      it "applies the connections sent with a downgrade to the pending subscription only" do
        travel_to(Time.zone.parse("2024-01-01T10:00:00")) do
          subscribe(external_id: "sub_1", connections: {payment: {code: "gocardless_eu"}})
        end

        travel_to(Time.zone.parse("2024-01-16T10:00:00")) do
          subscribe(external_id: "sub_1", plan_code: basic_plan.code, connections: {crm: {behavior: "skip"}})

          expect(customer.subscriptions.active.sole.billing_object_connections.sole).to have_attributes(category: "payment")
          expect(customer.subscriptions.pending.sole.billing_object_connections.sole).to have_attributes(category: "crm", behavior: "skip")
        end
      end
    end
  end

  describe "wallets and wallet transactions" do
    it "creates and updates the wallet overrides" do
      json = create_wallet(wallet_params(connections: {payment: {code: "gocardless_eu"}, crm: {behavior: "skip"}}))

      expect(json[:wallet][:connections]).to eq(
        "payment" => {"behavior" => "specific", "code" => "gocardless_eu"},
        "tax" => {"behavior" => "inherit", "code" => nil},
        "accounting" => {"behavior" => "inherit", "code" => "netsuite_main"},
        "crm" => {"behavior" => "skip", "code" => nil}
      )

      wallet = Wallet.find(json[:wallet][:lago_id])
      json = update_wallet(wallet, {connections: {payment: {behavior: "inherit"}, accounting: {code: "xero_eu"}}})

      expect(json[:wallet][:connections]).to eq(
        "payment" => {"behavior" => "inherit", "code" => "stripe_us"},
        "tax" => {"behavior" => "inherit", "code" => nil},
        "accounting" => {"behavior" => "specific", "code" => "xero_eu"},
        "crm" => {"behavior" => "skip", "code" => nil}
      )
      expect(wallet.billing_object_connections.reload.map(&:category)).to match_array(%w[accounting crm])
    end

    it "stores the top-up overrides and resolves the rest through the wallet" do
      wallet = create_wallet(wallet_params(connections: {payment: {code: "gocardless_eu"}}), as: :model)

      json = top_up(wallet, paid_credits: "5", connections: {accounting: {code: "xero_eu"}, crm: {behavior: "skip"}})

      expect(json[:wallet_transactions].sole[:connections]).to eq(
        "payment" => {"behavior" => "inherit", "code" => "gocardless_eu"},
        "tax" => {"behavior" => "inherit", "code" => nil},
        "accounting" => {"behavior" => "specific", "code" => "xero_eu"},
        "crm" => {"behavior" => "skip", "code" => nil}
      )
      transaction = WalletTransaction.find(json[:wallet_transactions].sole[:lago_id])
      expect(transaction.billing_object_connections.map(&:category)).to match_array(%w[accounting crm])
    end

    it "refuses unknown connections on wallets and top-ups" do
      expect { create_wallet(wallet_params(connections: {payment: {code: "unknown"}}), raise_on_error: false) }
        .not_to change(Wallet, :count)
      expect(response).to have_http_status(:unprocessable_content)
      expect(json[:error_details][:connections]).to include("connection_not_found")

      wallet = create_wallet(wallet_params, as: :model)

      expect { top_up(wallet, paid_credits: "5", connections: {payment: {code: "unknown"}}, raise_on_error: false) }
        .to not_change(WalletTransaction, :count)
        .and not_change(Invoice, :count)
      expect(response).to have_http_status(:unprocessable_content)
      expect(json[:error_details][:connections]).to include("connection_not_found")
    end
  end

  describe "recurring transaction rules", :premium do
    it "creates, updates and clears rule overrides through the wallet API" do
      json = create_wallet(wallet_params(connections: {accounting: {code: "xero_eu"}}, recurring_transaction_rules: [interval_rule(connections: {crm: {behavior: "skip"}})]))

      # The rule inherits the wallet's accounting override, and the customer default for payment.
      expect(rule_connections(json)).to eq(
        "payment" => {"behavior" => "inherit", "code" => "stripe_us"},
        "tax" => {"behavior" => "inherit", "code" => nil},
        "accounting" => {"behavior" => "inherit", "code" => "xero_eu"},
        "crm" => {"behavior" => "skip", "code" => nil}
      )

      wallet = Wallet.find(json[:wallet][:lago_id])
      rule = wallet.recurring_transaction_rules.sole
      rule_payload = interval_rule(lago_id: rule.id)

      # An omitted category keeps the stored choice.
      json = update_wallet(wallet, {recurring_transaction_rules: [rule_payload.merge(connections: {payment: {code: "gocardless_eu"}})]})
      expect(rule_connections(json)).to include(
        "payment" => {"behavior" => "specific", "code" => "gocardless_eu"},
        "crm" => {"behavior" => "skip", "code" => nil}
      )

      # A rule updated without connections keeps all its overrides.
      json = update_wallet(wallet, {recurring_transaction_rules: [rule_payload.merge(paid_credits: "20")]})
      expect(rule_connections(json)).to include(
        "payment" => {"behavior" => "specific", "code" => "gocardless_eu"},
        "crm" => {"behavior" => "skip", "code" => nil}
      )
      expect(rule.reload.paid_credits).to eq(20)

      # "inherit" removes the override.
      json = update_wallet(wallet, {recurring_transaction_rules: [rule_payload.merge(connections: {crm: {behavior: "inherit"}})]})
      expect(rule_connections(json)[:crm]).to eq("behavior" => "inherit", "code" => "salesforce_main")
      expect(rule.billing_object_connections.reload.map(&:category)).to eq(["payment"])
    end

    it "attaches connections to a rule added on update" do
      wallet = create_wallet(wallet_params, as: :model)

      json = update_wallet(wallet, {
        recurring_transaction_rules: [
          {trigger: "threshold", threshold_credits: "5", paid_credits: "10", granted_credits: "0", connections: {payment: {code: "gocardless_eu"}}}
        ]
      })

      rule = wallet.recurring_transaction_rules.active.sole
      expect(rule).to be_threshold
      expect(rule.billing_object_connections.sole).to have_attributes(category: "payment", payment_provider_customer_id: gocardless.id)
      expect(rule_connections(json)[:payment]).to eq("behavior" => "specific", "code" => "gocardless_eu")
    end

    it "keeps the override of a soft-deleted payment connection but routes to the default" do
      wallet = create_wallet(wallet_params(recurring_transaction_rules: [interval_rule(connections: {payment: {code: "gocardless_eu"}})]), as: :model)
      rule = wallet.recurring_transaction_rules.sole

      gocardless.update!(deleted_at: Time.current)

      expect(rule.billing_object_connections.count).to eq(1)
      expect(api_call { get_with_token(organization, "/api/v1/wallets/#{wallet.id}") }[:wallet][:recurring_transaction_rules].sole[:connections][:payment])
        .to eq("behavior" => "inherit", "code" => "stripe_us")
    end

    it "refuses invalid rule connections" do
      [
        [{payment: {code: "unknown"}}, "connection_not_found"],
        [{payment: {behavior: "nonsense"}}, "invalid_connection_behavior"],
        [{payment: {code: "gocardless_eu", behavior: "skip"}}, "invalid_connection_choice"]
      ].each do |connections, error_code|
        expect { create_wallet(wallet_params(recurring_transaction_rules: [interval_rule(connections:)]), raise_on_error: false) }
          .to not_change(Wallet, :count)
          .and not_change(RecurringTransactionRule, :count)
          .and not_change(BillingObjectConnection, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:error_details][:connections]).to include(error_code)
      end

      wallet = create_wallet(wallet_params(recurring_transaction_rules: [interval_rule(connections: {crm: {behavior: "skip"}})]), as: :model)
      rule = wallet.recurring_transaction_rules.sole

      update_wallet(wallet, {recurring_transaction_rules: [interval_rule(lago_id: rule.id, connections: {payment: {code: "unknown"}})]}, raise_on_error: false)
      expect(response).to have_http_status(:unprocessable_content)
      expect(json[:error_details][:connections]).to include("connection_not_found")
      expect(rule.billing_object_connections.reload.sole).to have_attributes(category: "crm", behavior: "skip")
    end
  end

  describe "GraphQL" do
    it "creates, reads and updates the overrides of a subscription" do
      data = create_subscription_mutation(
        customerId: customer.id, planId: plan.id, externalId: "sub_1", billingTime: "calendar",
        connections: {payment: {code: "gocardless_eu"}, accounting: {behavior: "skip"}}
      )["data"]["createSubscription"]

      expected_routing = routing(
        ["payment", "specific", "gocardless_eu"], ["tax", "inherit", nil], ["accounting", "skip", nil], ["crm", "inherit", "salesforce_main"]
      )
      expect(data["connections"]).to eq(expected_routing)
      expect(subscription_query("sub_1")["data"]["subscription"]["connections"]).to eq(expected_routing)

      data = update_subscription_mutation(id: data["id"], connections: {payment: {behavior: "inherit"}, accounting: {code: "xero_eu"}})["data"]["updateSubscription"]
      expect(data["connections"]).to eq(routing(
        ["payment", "inherit", "stripe_us"], ["tax", "inherit", nil], ["accounting", "specific", "xero_eu"], ["crm", "inherit", "salesforce_main"]
      ))
    end

    it "returns validation errors for connections that do not resolve" do
      result = create_subscription_mutation(
        customerId: customer.id, planId: plan.id, externalId: "sub_1", billingTime: "calendar", connections: {accounting: {code: "stripe_us"}}
      )

      expect(result["errors"].sole["extensions"]).to include("code" => "unprocessable_entity", "details" => {"connections" => ["connection_not_found"]})
      expect(Subscription.count).to eq(0)
    end

    it "creates the overrides of a wallet and of a top-up" do
      wallet_data = create_wallet_mutation(
        customerId: customer.id, name: "Credits", code: "credits", currency: "EUR", rateAmount: "1", priority: 50,
        connections: {payment: {code: "gocardless_eu"}}
      )["data"]["createCustomerWallet"]

      expect(wallet_data["connections"]).to eq(routing(
        ["payment", "specific", "gocardless_eu"], ["tax", "inherit", nil], ["accounting", "inherit", "netsuite_main"], ["crm", "inherit", "salesforce_main"]
      ))

      transaction_data = create_wallet_transaction_mutation(
        walletId: wallet_data["id"], paidCredits: "5", connections: {accounting: {code: "xero_eu"}}
      )["data"]["createCustomerWalletTransaction"]["collection"].sole

      expect(transaction_data["connections"]).to eq(routing(
        ["payment", "inherit", "gocardless_eu"], ["tax", "inherit", nil], ["accounting", "specific", "xero_eu"], ["crm", "inherit", "salesforce_main"]
      ))
    end

    it "updates the overrides of a wallet" do
      wallet_id = create_wallet_mutation(
        customerId: customer.id, name: "Credits", code: "credits", currency: "EUR", rateAmount: "1", priority: 50,
        connections: {payment: {code: "gocardless_eu"}, crm: {behavior: "skip"}}
      )["data"]["createCustomerWallet"]["id"]

      wallet_data = update_wallet_mutation(
        id: wallet_id, priority: 50, connections: {payment: {behavior: "inherit"}, accounting: {code: "xero_eu"}}
      )["data"]["updateCustomerWallet"]

      expect(wallet_data["connections"]).to eq(routing(
        ["payment", "inherit", "stripe_us"], ["tax", "inherit", nil], ["accounting", "specific", "xero_eu"], ["crm", "skip", nil]
      ))
    end

    it "creates and updates the overrides of a recurring transaction rule", :premium do
      rule = {trigger: "interval", interval: "monthly", paidCredits: "10", grantedCredits: "0"}

      wallet_data = create_wallet_mutation(
        customerId: customer.id, name: "Credits", code: "credits", currency: "EUR", rateAmount: "1", priority: 50,
        recurringTransactionRules: [rule.merge(connections: {crm: {behavior: "skip"}})]
      )["data"]["createCustomerWallet"]

      rule_data = wallet_data["recurringTransactionRules"].sole
      expect(rule_data["connections"]).to eq(routing(
        ["payment", "inherit", "stripe_us"], ["tax", "inherit", nil], ["accounting", "inherit", "netsuite_main"], ["crm", "skip", nil]
      ))

      wallet_data = update_wallet_mutation(
        id: wallet_data["id"], priority: 50,
        recurringTransactionRules: [rule.merge(lagoId: rule_data["lagoId"], connections: {payment: {code: "gocardless_eu"}, crm: {behavior: "inherit"}})]
      )["data"]["updateCustomerWallet"]

      expect(wallet_data["recurringTransactionRules"].sole).to eq(
        "lagoId" => rule_data["lagoId"],
        "connections" => routing(
          ["payment", "specific", "gocardless_eu"], ["tax", "inherit", nil], ["accounting", "inherit", "netsuite_main"], ["crm", "inherit", "salesforce_main"]
        )
      )
    end
  end
end
