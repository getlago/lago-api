# frozen_string_literal: true

# A customer with several connections per category: two payment connections, two accounting
# connections and one CRM connection, the first of each flagged as the default.
RSpec.shared_context "with multi connection customer" do
  let(:feature_flags) { ["multi_connection"] }
  let(:organization) { create(:organization, webhook_url: false, email_settings: [], feature_flags:) }
  let(:customer) { create(:customer, organization:, external_id: "cust_multi") }

  let(:stripe) { create(:stripe_customer, customer:, code: "stripe_us", is_default: true) }
  let(:gocardless) { create(:gocardless_customer, customer:, code: "gocardless_eu") }
  let(:netsuite) do
    create(:netsuite_customer, customer:, integration: create(:netsuite_integration, organization:), code: "netsuite_main", is_default: true)
  end
  let(:xero) { create(:xero_customer, customer:, integration: create(:xero_integration, organization:), code: "xero_eu") }
  let(:salesforce) do
    create(:salesforce_customer, customer:, integration: create(:salesforce_integration, organization:), code: "salesforce_main", is_default: true)
  end

  before do
    stripe
    gocardless
    netsuite
    xero
    salesforce
  end

  # The connections an invoice was snapshotted with, by category.
  def snapshot(invoice)
    invoice.invoice_connections.to_h { [it.category, it.connection] }
  end
end

# REST helpers for subscriptions and wallets, usable with or without the multi_connection flag.
# The including group defines `organization`, `customer` and, for `subscribe`, `plan`.
RSpec.shared_context "with billing object REST helpers" do
  def subscribe(external_id:, plan_code: plan.code, connections: nil, **kwargs)
    create_subscription(
      {external_customer_id: customer.external_id, external_id:, plan_code:, billing_time: "calendar", connections:}.compact,
      **kwargs
    )
  end

  def wallet_params(**params)
    {external_customer_id: customer.external_id, name: "Credits", code: "credits", rate_amount: "1", currency: "EUR"}.merge(params)
  end

  def update_wallet(wallet, params, **kwargs)
    api_call(**kwargs) { put_with_token(organization, "/api/v1/wallets/#{wallet.id}", {wallet: params}) }
  end

  def top_up(wallet, raise_on_error: true, **params)
    create_wallet_transaction({wallet_id: wallet.id, **params}, raise_on_error:)
  end

  def interval_rule(**params)
    {trigger: "interval", interval: "monthly", paid_credits: "10", granted_credits: "0"}.merge(params)
  end
end

RSpec.shared_context "with connections GraphQL mutations" do
  include GraphQLHelper

  let(:membership) { create(:membership, organization:) }
  let(:connections_fields) { "connections { category behavior code }" }
  let(:wallet_fields) { "id #{connections_fields} recurringTransactionRules { lagoId #{connections_fields} }" }

  def graphql(query, permissions, variables = {})
    result = execute_graphql(current_user: membership.user, current_organization: organization, permissions:, query:, variables:)
    perform_all_enqueued_jobs
    result
  end

  def create_subscription_mutation(input)
    graphql(<<~GQL, "subscriptions:create", {input:})
      mutation($input: CreateSubscriptionInput!) {
        createSubscription(input: $input) { id externalId #{connections_fields} }
      }
    GQL
  end

  def update_subscription_mutation(input)
    graphql(<<~GQL, "subscriptions:update", {input:})
      mutation($input: UpdateSubscriptionInput!) {
        updateSubscription(input: $input) { id #{connections_fields} }
      }
    GQL
  end

  def subscription_query(external_id)
    graphql(<<~GQL, "subscriptions:view", {externalId: external_id})
      query($externalId: ID) {
        subscription(externalId: $externalId) { id #{connections_fields} }
      }
    GQL
  end

  def create_invoice_mutation(input)
    graphql(<<~GQL, "invoices:create", {input:})
      mutation($input: CreateInvoiceInput!) {
        createInvoice(input: $input) { id }
      }
    GQL
  end

  # Creating a wallet with recurring transaction rules also needs the permission to update it.
  def create_wallet_mutation(input)
    graphql(<<~GQL, %w[wallets:create wallets:update], {input:})
      mutation($input: CreateCustomerWalletInput!) {
        createCustomerWallet(input: $input) { #{wallet_fields} }
      }
    GQL
  end

  def update_wallet_mutation(input)
    graphql(<<~GQL, "wallets:update", {input:})
      mutation($input: UpdateCustomerWalletInput!) {
        updateCustomerWallet(input: $input) { #{wallet_fields} }
      }
    GQL
  end

  def create_wallet_transaction_mutation(input)
    graphql(<<~GQL, "wallets:top_up", {input:})
      mutation($input: CreateCustomerWalletTransactionInput!) {
        createCustomerWalletTransaction(input: $input) { collection { id #{connections_fields} } }
      }
    GQL
  end

  def set_default_payment_connection(connection)
    result = graphql(<<~GQL, "customers:update", {input: {id: connection.id}})
      mutation($input: SetPaymentProviderCustomerAsDefaultInput!) {
        setPaymentProviderCustomerAsDefault(input: $input) { id }
      }
    GQL
    expect(result["errors"]).to be_nil
  end

  def destroy_payment_connection(connection)
    result = graphql(<<~GQL, "customers:update", {input: {id: connection.id}})
      mutation($input: DestroyPaymentProviderCustomerInput!) {
        destroyPaymentProviderCustomer(input: $input) { id }
      }
    GQL
    expect(result["errors"]).to be_nil
  end

  def regenerate_invoice_mutation(input)
    graphql(<<~GQL, "invoices:update", {input:})
      mutation($input: RegenerateInvoiceInput!) {
        regenerateFromVoided(input: $input) { id }
      }
    GQL
  end

  # The GraphQL routing list, one entry per [category, behavior, code].
  def routing(*entries)
    entries.map { |category, behavior, code| {"category" => category, "behavior" => behavior, "code" => code} }
  end
end
