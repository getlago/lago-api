# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::TaxesResolver do
  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:user) { create_default(:user) }
  let(:query) do
    <<~GQL
      query {
        taxes(limit: 5) {
          collection { id name }
          metadata { currentPage, totalCount }
        }
      }
    GQL
  end
  let(:organization) { membership.organization }
  let(:tax) { create(:tax, organization:) }

  let_it_be(:membership) { create_default(:membership) }

  before { tax }

  it "returns a list of taxes" do
    result = execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      query:
    )

    taxes_response = result["data"]["taxes"]

    expect(taxes_response["collection"].first).to include(
      "id" => tax.id,
      "name" => tax.name
    )

    expect(taxes_response["metadata"]).to include(
      "currentPage" => 1,
      "totalCount" => 1
    )
  end

  context "when a tax is applied to the default billing entity" do
    let(:query) do
      <<~GQL
        query {
          taxes(limit: 5) {
            collection { id appliedToOrganization appliedToBillingEntitiesCodes }
          }
        }
      GQL
    end

    let(:tax) { create(:tax, :applied_to_billing_entity, organization:) }

    it "resolves applied_to_organization from the billing entity join" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        query:
      )

      tax_response = result["data"]["taxes"]["collection"].first

      expect(tax_response["appliedToOrganization"]).to eq(true)
      expect(tax_response["appliedToBillingEntitiesCodes"]).to eq([organization.default_billing_entity.code])
    end
  end

  context "when querying the customers count" do
    let(:query) do
      <<~GQL
        query($limit: Int) {
          taxes(limit: $limit) {
            collection { id customersCount }
          }
        }
      GQL
    end

    let(:other_taxes) { create_list(:tax, 2, organization:) }

    before do
      create_list(:customer, 2, organization:).each do |customer|
        create(:customer_applied_tax, customer:, tax:, organization:)
      end
      create(:customer_applied_tax, customer: create(:customer, organization:), tax: other_taxes.first, organization:)
      create(:customer_applied_tax, customer: create(:customer, organization:, deleted_at: Time.current), tax:, organization:)
      create(:billing_entity_applied_tax, tax: other_taxes.second, billing_entity: organization.default_billing_entity)
      create(:customer, organization:)
    end

    def execute_counting_customer_count_queries(limit:)
      queries = []
      callback = ->(*, payload) { queries << payload[:sql] if payload[:sql].include?("customers_taxes") }
      result = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        execute_graphql(current_user: membership.user, current_organization: organization, query:, variables: {limit:})
      end
      [result, queries.size]
    end

    it "returns each tax's count with the same number of queries for one tax and for several" do
      single_tax_result, single_tax_query_count = execute_counting_customer_count_queries(limit: 1)
      result, query_count = execute_counting_customer_count_queries(limit: 5)

      counts = result["data"]["taxes"]["collection"].to_h { [it["id"], it["customersCount"]] }
      expect(counts).to eq(
        tax.id => 2, # 2 kept direct customers, the discarded one left out
        other_taxes.first.id => 1, # 1 direct customer
        other_taxes.second.id => 1 # 1 customer of the taxed default billing entity without own tax
      )
      expect(single_tax_result["data"]["taxes"]["collection"].size).to eq(1)
      expect(query_count).to eq(single_tax_query_count)
    end
  end

  context "without current organization" do
    it "returns an error" do
      result = execute_graphql(current_user: membership.user, query:)

      expect_graphql_error(result:, message: "Missing organization id")
    end
  end

  context "when not member of the organization" do
    it "returns an error" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: create(:organization),
        query:
      )

      expect_graphql_error(result:, message: "Not in organization")
    end
  end
end
