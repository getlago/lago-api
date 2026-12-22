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

RSpec.shared_context "with connections GraphQL mutations" do
  include GraphQLHelper

  let(:membership) { create(:membership, organization:) }
  let(:connections_fields) { "connections { category behavior code }" }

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

  def create_wallet_mutation(input)
    graphql(<<~GQL, "wallets:create", {input:})
      mutation($input: CreateCustomerWalletInput!) {
        createCustomerWallet(input: $input) { id #{connections_fields} }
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

  # The GraphQL routing list, one entry per [category, behavior, code].
  def routing(*entries)
    entries.map { |category, behavior, code| {"category" => category, "behavior" => behavior, "code" => code} }
  end
end
