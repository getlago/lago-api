# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::Wallets::Update, :premium do
  let(:required_permission) { "wallets:update" }
  let(:billable_metric) { create(:billable_metric, organization: membership.organization) }
  let(:subscription) { create(:subscription, customer:) }
  let(:wallet) { create(:wallet, customer:, purchase_order_number: wallet_purchase_order_number) }
  let(:wallet_purchase_order_number) { nil }
  let(:expiration_at) { (Time.zone.now + 1.year) }
  let(:recurring_transaction_rule) do
    create(:recurring_transaction_rule, wallet:, purchase_order_number: recurring_transaction_rule_purchase_order_number)
  end
  let(:recurring_transaction_rule_purchase_order_number) { nil }
  let(:mutation) do
    <<-GQL
      mutation($input: UpdateCustomerWalletInput!) {
        updateCustomerWallet(input: $input) {
          id
          code
          name
          priority
          purchaseOrderNumber
          status
          expirationAt
          invoiceRequiresSuccessfulPayment
          paidTopUpMinAmountCents
          paidTopUpMaxAmountCents
          metadata {
            key
            value
          }
          recurringTransactionRules {
            lagoId
            method
            trigger
            interval
            thresholdCredits
            paidCredits
            grantedCredits
            grantsTargetTopUp
            targetOngoingBalance
            invoiceRequiresSuccessfulPayment
            ignorePaidTopUpLimits
            expirationAt
            transactionMetadata {
              key
              value
            }
            transactionName
            purchaseOrderNumber
          }
          appliesTo {
            feeTypes
            billableMetrics {
              id
            }
          }
        }
      }
    GQL
  end

  let_it_be(:organization, refind: true) { create_default(:organization) }
  let_it_be(:plan, refind: true) { create_default(:plan) }
  let_it_be(:membership, refind: true) { create_default(:membership) }
  let_it_be(:customer, refind: true) { create_default(:customer, organization:) }

  before do
    subscription
    recurring_transaction_rule
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "wallets:update"

  it "updates a wallet" do
    result = execute_graphql(
      current_organization: organization,
      current_user: membership.user,
      permissions: required_permission,
      query: mutation,
      variables: {
        input: {
          id: wallet.id,
          name: "New name",
          priority: 22,
          purchaseOrderNumber: "PO-123",
          expirationAt: expiration_at.iso8601,
          invoiceRequiresSuccessfulPayment: true,
          paidTopUpMinAmountCents: 1_00,
          paidTopUpMaxAmountCents: 100_00,
          recurringTransactionRules: [
            {
              lagoId: recurring_transaction_rule.id,
              method: "target",
              trigger: "interval",
              interval: "weekly",
              paidCredits: "22.2",
              grantedCredits: "22.2",
              targetOngoingBalance: "300",
              invoiceRequiresSuccessfulPayment: true,
              ignorePaidTopUpLimits: true,
              grantsTargetTopUp: false,
              expirationAt: expiration_at.iso8601,
              transactionMetadata: [
                {key: "example_key", value: "example_value"},
                {key: "another_key", value: "another_value"}
              ],
              transactionName: "Updated Credits Transaction",
              purchaseOrderNumber: "PO-456"
            }
          ],
          appliesTo: {
            feeTypes: %w[subscription],
            billableMetricIds: [billable_metric.id]
          }
        }
      }
    )

    result_data = result["data"]["updateCustomerWallet"]

    expect(result_data).to include(
      "id" => wallet.id,
      "code" => wallet.code,
      "name" => "New name",
      "priority" => 22,
      "purchaseOrderNumber" => "PO-123",
      "status" => "active",
      "invoiceRequiresSuccessfulPayment" => true,
      "expirationAt" => expiration_at.iso8601,
      "paidTopUpMinAmountCents" => "100",
      "paidTopUpMaxAmountCents" => "10000"
    )

    expect(result_data["recurringTransactionRules"].count).to eq(1)
    expect(result_data["recurringTransactionRules"][0]["transactionMetadata"]).to contain_exactly(
      {"key" => "example_key", "value" => "example_value"},
      {"key" => "another_key", "value" => "another_value"}
    )
    expect(result_data["recurringTransactionRules"][0]["transactionName"]).to eq("Updated Credits Transaction")
    expect(result_data["recurringTransactionRules"][0]["purchaseOrderNumber"]).to eq("PO-456")
    expect(result_data["recurringTransactionRules"][0]).to include(
      "lagoId" => recurring_transaction_rule.id,
      "method" => "target",
      "trigger" => "interval",
      "interval" => "weekly",
      "paidCredits" => "22.2",
      "grantedCredits" => "22.2",
      "targetOngoingBalance" => "300.0",
      "invoiceRequiresSuccessfulPayment" => true,
      "ignorePaidTopUpLimits" => true,
      "grantsTargetTopUp" => false
    )
    expect(result_data["appliesTo"]["feeTypes"]).to eq(["subscription"])
    expect(result_data["appliesTo"]["billableMetrics"].first["id"]).to eq(billable_metric.id)

    expect(SendWebhookJob).to have_been_enqueued.with("wallet.updated", Wallet)
  end

  context "when the organization has top_prio_wallet_stamping" do
    let(:code) { "wallet_b" }
    let(:result) do
      execute_graphql(
        current_organization: organization,
        current_user: membership.user,
        permissions: required_permission,
        query: mutation,
        variables: {input: {id: wallet.id, code:, priority: wallet.priority}}
      )
    end

    before do
      wallet.update!(code: "wallet_a")
      Organization.where(id: organization.id).update_all(feature_flags: ["top_prio_wallet_stamping"]) # rubocop:disable Rails/SkipsModelValidations
    end

    it "refuses a different code" do
      expect_unprocessable_entity(result, details: {code: ["value_cannot_be_changed"]})
      expect(wallet.reload.code).to eq("wallet_a")
    end

    context "with the same code" do
      let(:code) { "wallet_a" }

      it "updates the wallet" do
        expect(result["data"]["updateCustomerWallet"]["code"]).to eq("wallet_a")
      end
    end
  end

  context "when wallet purchase order number is present and recurring rule purchase order number is nil" do
    let(:recurring_transaction_rule_purchase_order_number) { "PO-OLD-RULE" }

    it "updates the wallet purchase order number and clears the recurring rule purchase order number" do
      result = execute_graphql(
        current_organization: organization,
        current_user: membership.user,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            id: wallet.id,
            priority: 22,
            purchaseOrderNumber: "PO-WALLET-123",
            recurringTransactionRules: [
              {
                lagoId: recurring_transaction_rule.id,
                trigger: "interval",
                interval: "weekly",
                paidCredits: "22.2",
                grantedCredits: "22.2",
                purchaseOrderNumber: nil
              }
            ]
          }
        }
      )

      result_data = result["data"]["updateCustomerWallet"]

      expect(result_data["purchaseOrderNumber"]).to eq("PO-WALLET-123")
      expect(result_data["recurringTransactionRules"][0]["purchaseOrderNumber"]).to be_nil
      expect(wallet.reload.purchase_order_number).to eq("PO-WALLET-123")
      expect(recurring_transaction_rule.reload.purchase_order_number).to be_nil
    end
  end

  context "when wallet purchase order number is nil and recurring rule purchase order number is present" do
    let(:wallet_purchase_order_number) { "PO-OLD-WALLET" }

    it "clears the wallet purchase order number and updates the recurring rule purchase order number" do
      result = execute_graphql(
        current_organization: organization,
        current_user: membership.user,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            id: wallet.id,
            priority: 22,
            purchaseOrderNumber: nil,
            recurringTransactionRules: [
              {
                lagoId: recurring_transaction_rule.id,
                trigger: "interval",
                interval: "weekly",
                paidCredits: "22.2",
                grantedCredits: "22.2",
                purchaseOrderNumber: "PO-RULE-456"
              }
            ]
          }
        }
      )

      result_data = result["data"]["updateCustomerWallet"]

      expect(result_data["purchaseOrderNumber"]).to be_nil
      expect(result_data["recurringTransactionRules"][0]["purchaseOrderNumber"]).to eq("PO-RULE-456")
      expect(wallet.reload.purchase_order_number).to be_nil
      expect(recurring_transaction_rule.reload.purchase_order_number).to eq("PO-RULE-456")
    end
  end

  context "with metadata" do
    it "updates a wallet with metadata" do
      result = execute_graphql(
        current_organization: organization,
        current_user: membership.user,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            id: wallet.id,
            name: "Wallet with Metadata",
            priority: 22,
            metadata: [
              {key: "env", value: "staging"},
              {key: "region", value: "us-east"}
            ]
          }
        }
      )

      result_data = result["data"]["updateCustomerWallet"]

      expect(result_data["id"]).to eq(wallet.id)
      expect(result_data["name"]).to eq("Wallet with Metadata")
      expect(result_data["metadata"]).to contain_exactly(
        {"key" => "env", "value" => "staging"},
        {"key" => "region", "value" => "us-east"}
      )
    end

    context "when metadata is null" do
      before { create(:item_metadata, owner: wallet, organization:, value: {"env" => "staging"}) }

      it "deletes the metadata" do
        result = execute_graphql(
          current_organization: organization,
          current_user: membership.user,
          permissions: required_permission,
          query: mutation,
          variables: {input: {id: wallet.id, priority: wallet.priority, metadata: nil}}
        )

        expect(result["errors"]).to be_nil
        expect(result["data"]["updateCustomerWallet"]["metadata"]).to be_nil
        expect(Metadata::ItemMetadata.where(owner: wallet)).not_to exist
      end
    end
  end

  context "when updating code" do
    it "updates a wallet with the new code" do
      result = execute_graphql(
        current_organization: organization,
        current_user: membership.user,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            id: wallet.id,
            code: "updated_code",
            priority: 22
          }
        }
      )

      result_data = result["data"]["updateCustomerWallet"]

      expect(result_data["id"]).to eq(wallet.id)
      expect(result_data["code"]).to eq("updated_code")
    end
  end

  context "when updating code to a value already taken for the customer" do
    before do
      create(:wallet, customer:, code: "existing_code")
    end

    it "returns an error" do
      result = execute_graphql(
        current_organization: organization,
        current_user: membership.user,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            id: wallet.id,
            code: "existing_code",
            priority: 22
          }
        }
      )

      expect_unprocessable_entity(result, details: {code: ["value_already_exist"]})
    end
  end

  context "when updating billing_entity_id with multi_entity_billing enabled" do
    let(:billing_entity) { create(:billing_entity, organization:) }

    it "updates the wallet's billing entity" do
      result = execute_graphql(
        current_organization: organization,
        current_user: membership.user,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            id: wallet.id,
            billingEntityId: billing_entity.id,
            priority: 22
          }
        }
      )

      expect(result["data"]["updateCustomerWallet"]["id"]).to eq(wallet.id)
      expect(wallet.reload.billing_entity_id).to eq(billing_entity.id)
    end
  end

  context "with connections" do
    let(:stripe_connection) { create(:stripe_customer, customer:, code: "stripe_us") }

    let(:connections_mutation) do
      <<-GQL
        mutation($input: UpdateCustomerWalletInput!) {
          updateCustomerWallet(input: $input) {
            id
            recurringTransactionRules { lagoId }
          }
        }
      GQL
    end

    def update_wallet(input)
      execute_graphql(
        current_organization: organization,
        current_user: membership.user,
        permissions: required_permission,
        query: connections_mutation,
        variables: {input: {id: wallet.id, priority: 1}.merge(input)}
      )
    end

    before do
      organization.enable_feature_flag!(:multi_connection)
      stripe_connection
    end

    it "pins the connection on the wallet" do
      update_wallet(connections: {payment: {code: "stripe_us"}})

      expect(wallet.reload.effective_payment_connection).to eq(stripe_connection)
    end

    it "clears the override when inherit is sent" do
      create(:billing_object_connection, owner: wallet, organization:, category: "payment", behavior: "skip")

      expect { update_wallet(connections: {payment: {behavior: "inherit"}}) }
        .to change(BillingObjectConnection, :count).by(-1)

      expect(wallet.reload.billing_object_connections).to be_empty
    end

    it "pins a per-rule connection through the rule update path" do
      recurring_transaction_rule

      update_wallet(
        recurringTransactionRules: [
          {
            lagoId: recurring_transaction_rule.id,
            trigger: "interval",
            interval: "monthly",
            connections: {payment: {code: "stripe_us"}}
          }
        ]
      )

      rule = wallet.reload.recurring_transaction_rules.active.sole
      expect(rule.id).to eq(recurring_transaction_rule.id)
      expect(rule.billing_object_connections.sole).to have_attributes(
        category: "payment",
        behavior: "specific",
        payment_provider_customer_id: stripe_connection.id
      )
    end

    it "returns a validation error when the code does not resolve" do
      result = update_wallet(connections: {payment: {code: "nope"}})

      expect(result["errors"].first["extensions"]["details"]["connections"]).to include("connection_not_found")
    end

    it "returns a forbidden error when the multi_connection flag is disabled" do
      organization.disable_feature_flag!(:multi_connection)

      result = update_wallet(connections: {payment: {code: "stripe_us"}})

      expect(result["errors"].first["extensions"]["code"]).to eq("feature_unavailable")
    end
  end

  context "with payment_term" do
    let(:wallet) { create(:wallet, customer:, payment_term: {"term_type" => "net", "days" => 30}) }
    let(:payment_term_mutation) do
      <<~GQL
        mutation($input: UpdateCustomerWalletInput!) {
          updateCustomerWallet(input: $input) {
            id
            paymentTerm { termType days dayOfMonth monthOffset }
          }
        }
      GQL
    end

    def update_wallet(payment_term)
      execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query: payment_term_mutation,
        variables: {input: {id: wallet.id, priority: wallet.priority, paymentTerm: payment_term}}
      )
    end

    it "updates the term" do
      response = update_wallet({termType: "end_of_month"})

      expect(response["errors"]).to be_nil
      expect(response.dig("data", "updateCustomerWallet", "paymentTerm")).to eq("termType" => "end_of_month", "days" => nil, "dayOfMonth" => nil, "monthOffset" => nil)
      expect(wallet.reload.payment_term).to eq("term_type" => "end_of_month")
    end

    it "clears the term when null is sent" do
      response = update_wallet(nil)

      expect(response["errors"]).to be_nil
      expect(response.dig("data", "updateCustomerWallet", "paymentTerm")).to be_nil
      expect(wallet.reload.payment_term).to be_nil
    end
  end
end
