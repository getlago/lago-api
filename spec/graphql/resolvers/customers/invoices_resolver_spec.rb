# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::Customers::InvoicesResolver do
  let_it_be(:plan) { create_default(:plan) }
  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:user) { create_default(:user) }
  let(:required_permission) { "invoices:view" }
  let(:organization) { membership.organization }
  let(:subscription) { create(:subscription, customer:, organization:) }
  let(:draft_invoice) { create(:invoice, :draft, customer:, organization:) }
  let(:finalized_invoice) { create(:invoice, customer:, organization:) }
  let(:query) do
    <<~GQL
      query($customerId: ID!) {
        customerInvoices(customerId: $customerId) {
          collection { id }
          metadata { currentPage, totalCount }
        }
      }
    GQL
  end

  let_it_be(:membership) { create_default(:membership) }
  let_it_be(:customer) { create_default(:customer, organization:) }

  before do
    subscription
    draft_invoice
    finalized_invoice
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "invoices:view"

  it "returns a list of invoices" do
    result = execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query:,
      variables: {customerId: customer.id}
    )

    invoices_response = result["data"]["customerInvoices"]

    expect(invoices_response["collection"].count).to eq(customer.invoices.count)
    expect(invoices_response["collection"].pluck("id")).to contain_exactly(draft_invoice.id, finalized_invoice.id)
    expect(invoices_response["metadata"]["currentPage"]).to eq(1)
    expect(invoices_response["metadata"]["totalCount"]).to eq(2)
  end

  context "with filter on status" do
    let(:query) do
      <<~GQL
        query($customerId: ID!, $status: [InvoiceStatusTypeEnum!]) {
          customerInvoices(customerId: $customerId, status: $status) {
            collection { id }
            metadata { currentPage, totalCount }
          }
        }
      GQL
    end

    it "only returns draft invoice" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query:,
        variables: {customerId: customer.id, status: ["draft"]}
      )

      invoices_response = result["data"]["customerInvoices"]

      expect(invoices_response["collection"].count).to eq(1)
      expect(invoices_response["collection"].first["id"]).to eq(draft_invoice.id)
      expect(invoices_response["metadata"]["totalCount"]).to eq(1)
    end
  end

  context "with filter on currency" do
    let(:query) do
      <<~GQL
        query($customerId: ID!, $currency: CurrencyEnum) {
          customerInvoices(customerId: $customerId, currency: $currency) {
            collection { id }
            metadata { currentPage, totalCount }
          }
        }
      GQL
    end

    let!(:usd_invoice) { create(:invoice, customer:, organization:, currency: "USD") }

    it "returns only invoices matching the currency" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query:,
        variables: {customerId: customer.id, currency: "USD"}
      )

      invoices_response = result["data"]["customerInvoices"]

      expect(invoices_response["collection"].pluck("id")).to contain_exactly(usd_invoice.id)
    end
  end

  context "with filter on billing_entity_ids" do
    let(:query) do
      <<~GQL
        query($customerId: ID!, $billingEntityIds: [ID!]) {
          customerInvoices(customerId: $customerId, billingEntityIds: $billingEntityIds) {
            collection { id }
            metadata { currentPage, totalCount }
          }
        }
      GQL
    end

    let(:other_billing_entity) { create(:billing_entity, organization:) }
    let!(:other_be_invoice) { create(:invoice, customer:, organization:, billing_entity: other_billing_entity) }

    it "returns only invoices for the specified billing entities" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query:,
        variables: {customerId: customer.id, billingEntityIds: [other_billing_entity.id]}
      )

      invoices_response = result["data"]["customerInvoices"]

      expect(invoices_response["collection"].pluck("id")).to contain_exactly(other_be_invoice.id)
    end
  end

  context "with combined currency, billing_entity_ids, and status filters" do
    let(:query) do
      <<~GQL
        query(
          $customerId: ID!,
          $currency: CurrencyEnum,
          $billingEntityIds: [ID!],
          $status: [InvoiceStatusTypeEnum!]
        ) {
          customerInvoices(
            customerId: $customerId,
            currency: $currency,
            billingEntityIds: $billingEntityIds,
            status: $status
          ) {
            collection { id }
            metadata { currentPage, totalCount }
          }
        }
      GQL
    end

    let(:target_billing_entity) { create(:billing_entity, organization:) }
    let!(:target_invoice) do
      create(:invoice, customer:, organization:, currency: "USD", billing_entity: target_billing_entity)
    end

    before do
      create(:invoice, customer:, organization:, currency: "EUR", billing_entity: target_billing_entity)
      create(:invoice, customer:, organization:, currency: "USD")
      create(:invoice, :draft, customer:, organization:, currency: "USD", billing_entity: target_billing_entity)
    end

    it "returns only invoices matching all filters" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query:,
        variables: {
          customerId: customer.id,
          currency: "USD",
          billingEntityIds: [target_billing_entity.id],
          status: ["finalized"]
        }
      )

      invoices_response = result["data"]["customerInvoices"]

      expect(invoices_response["collection"].pluck("id")).to contain_exactly(target_invoice.id)
    end
  end

  context "when not member of the organization" do
    it "returns an error" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: create(:organization),
        query:,
        variables: {customerId: customer.id}
      )

      expect_graphql_error(
        result:,
        message: "Not in organization"
      )
    end
  end

  context "when selecting integrationSyncable on product catalog invoices" do
    subject(:result) do
      execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query:,
        variables: {customerId: customer.id}
      )
    end

    let(:query) do
      <<~GQL
        query($customerId: ID!) {
          customerInvoices(customerId: $customerId) {
            collection { id integrationSyncable }
          }
        }
      GQL
    end

    let(:catalog_invoices) do
      Array.new(3) do
        invoice = create(:invoice, organization:, customer:, invoice_type: :advance_charges, status: :finalized)
        contract_rate_card = create(:contract_rate_card, organization:)
        create(
          :fee,
          invoice:,
          organization:,
          subscription: nil,
          fee_type: :product,
          invoiceable: contract_rate_card.rate_card.product,
          contract: contract_rate_card.contract,
          contract_rate_card:,
          rate_card_rate: create(:rate_card_rate, organization:, rate_card: contract_rate_card.rate_card)
        )
        invoice
      end
    end

    before do
      integration = create(:netsuite_integration, organization:, sync_invoices: true)
      create(:netsuite_customer, integration:, customer:)
      catalog_invoices
    end

    it "checks the invoices for contract fees in one query and returns them as syncable" do
      contract_fee_queries = capture_sql { result }.grep(/"contract_id" IS NOT NULL/)
      syncable_by_id = result.dig("data", "customerInvoices", "collection").to_h { |invoice| [invoice["id"], invoice["integrationSyncable"]] }

      expect(contract_fee_queries.size).to eq(1)
      expect(syncable_by_id.values_at(*catalog_invoices.map(&:id))).to eq([true, true, true])
      expect(syncable_by_id[draft_invoice.id]).to be(false)
    end
  end

  context "when preloading offset amounts" do
    subject do
      execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query:,
        variables: {customerId: customer.id}
      )
    end

    let(:query) do
      <<~GQL
        query($customerId: ID!) {
          customerInvoices(customerId: $customerId) {
            collection { id totalDueAmountCents totalSettledAmountCents }
            metadata { currentPage, totalCount }
          }
        }
      GQL
    end
    let(:preloadable_invoices) { [draft_invoice, finalized_invoice] }

    include_examples "preloads offset amounts"
  end

  context "when query fails" do
    it "returns an error" do
      allow(InvoicesQuery).to receive(:call).and_return(
        InvoicesQuery::Result.new.tap { |r| r.validation_failure!(errors: {base: ["test_error"]}) }
      )

      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query:,
        variables: {customerId: customer.id}
      )

      expect_graphql_error(result:, message: "Unprocessable Entity")
    end
  end

  context "when customer does not exists" do
    it "returns no results" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query:,
        variables: {customerId: "123456"}
      )

      invoices_response = result["data"]["customerInvoices"]

      expect(invoices_response["collection"].count).to eq(0)
    end
  end
end
