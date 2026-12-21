# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::ActivityLogResolver, clickhouse: true do
  let_it_be(:plan) { create_default(:plan) }
  let_it_be(:customer) { create_default(:customer) }
  let_it_be(:billable_metric) { create_default(:billable_metric) }
  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:user) { create_default(:user) }
  let(:required_permission) { "audit_logs:view" }
  let(:organization) { membership.organization }
  let(:clickhouse_activity_log) { create(:clickhouse_activity_log, membership:) }
  let(:query) do
    <<~GQL
      query($activityLogId: ID!) {
        activityLog(activityId: $activityLogId) {
          activityId
          activityObjectChanges
        }
      }
    GQL
  end

  let_it_be(:membership) { create_default(:membership) }

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "audit_logs:view"

  shared_examples "blocked feature" do |message|
    it "returns an error" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query:,
        variables: {activityLogId: clickhouse_activity_log.activity_id}
      )

      expect_graphql_error(result:, message:)
    end
  end

  context "without premium feature" do
    it_behaves_like "blocked feature", "unauthorized"
  end

  context "without database configuration", :premium do
    before do
      ENV["LAGO_KAFKA_BOOTSTRAP_SERVERS"] = nil
      ENV["LAGO_KAFKA_ACTIVITY_LOGS_TOPIC"] = nil
      ENV["LAGO_CLICKHOUSE_ENABLED"] = nil
    end

    it_behaves_like "blocked feature", "feature_unavailable"
  end

  context "with premium feature", :premium do
    it "returns a single activity log with parsed object changes" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query:,
        variables: {activityLogId: clickhouse_activity_log.activity_id}
      )

      activity_log_response = result["data"]["activityLog"]

      expect(activity_log_response["activityId"]).to eq(clickhouse_activity_log.activity_id)
      expect(activity_log_response["activityObjectChanges"]).to eq("foo" => {"old" => "bar", "new" => "baz"})
    end

    context "when the resource has a GraphQL type" do
      let(:query) do
        <<~GQL
          query($activityLogId: ID!) {
            activityLog(activityId: $activityLogId) {
              activityId
              resource { ... on BillableMetric { id } }
            }
          }
        GQL
      end

      it "returns the activity log with its resource" do
        result = execute_graphql(
          current_user: membership.user,
          current_organization: organization,
          permissions: required_permission,
          query:,
          variables: {activityLogId: clickhouse_activity_log.activity_id}
        )

        expect(result["errors"]).to be_nil
        expect(result["data"]["activityLog"]["resource"]).to eq("id" => clickhouse_activity_log.resource_id)
      end
    end

    context "when the resource is a wallet record" do
      let(:query) do
        <<~GQL
          query($activityLogId: ID!) {
            activityLog(activityId: $activityLogId) {
              activityId
              resource {
                __typename
                ... on PlanWallet { id }
                ... on ContractWallet { id }
                ... on WalletCreditAllocation { id walletId }
              }
            }
          }
        GQL
      end

      let(:clickhouse_activity_log) do
        create(:clickhouse_activity_log, membership:, organization:, resource:, activity_type:)
      end
      let(:feature_flags) { %w[product_catalog catalog_wallets] }
      let(:organization) { Organization.find(membership.organization_id).tap { it.update!(feature_flags:) } }

      context "with a plan wallet" do
        let(:resource) { create(:plan_wallet, organization:) }
        let(:activity_type) { "plan_wallet.created" }

        it "returns the wallet as its resource" do
          result = execute_graphql(
            current_user: membership.user,
            current_organization: organization,
            permissions: required_permission,
            query:,
            variables: {activityLogId: clickhouse_activity_log.activity_id}
          )

          expect(result["errors"]).to be_nil
          expect(result["data"]["activityLog"]).to eq(
            "activityId" => clickhouse_activity_log.activity_id,
            "resource" => {"__typename" => "PlanWallet", "id" => resource.id}
          )
        end
      end

      context "with a contract wallet" do
        let(:resource) { create(:catalog_wallet, organization:) }
        let(:activity_type) { "contract_wallet.created" }

        it "returns the wallet as its resource" do
          result = execute_graphql(
            current_user: membership.user,
            current_organization: organization,
            permissions: required_permission,
            query:,
            variables: {activityLogId: clickhouse_activity_log.activity_id}
          )

          expect(result["errors"]).to be_nil
          expect(result["data"]["activityLog"]).to eq(
            "activityId" => clickhouse_activity_log.activity_id,
            "resource" => {"__typename" => "ContractWallet", "id" => resource.id}
          )
        end
      end

      context "with a deleted contract wallet" do
        let(:resource) { create(:catalog_wallet, organization:, deleted_at: Time.current) }
        let(:activity_type) { "contract_wallet.deleted" }

        it "returns the deleted wallet as its resource" do
          result = execute_graphql(
            current_user: membership.user,
            current_organization: organization,
            permissions: required_permission,
            query:,
            variables: {activityLogId: clickhouse_activity_log.activity_id}
          )

          expect(result["errors"]).to be_nil
          expect(result["data"]["activityLog"]).to eq(
            "activityId" => clickhouse_activity_log.activity_id,
            "resource" => {"__typename" => "ContractWallet", "id" => resource.id}
          )
        end
      end

      context "with a plan wallet credit allocation" do
        let(:resource) { create(:plan_wallet_credit_allocation, organization:) }
        let(:activity_type) { "plan_wallet_credit_allocation.created" }

        it "returns the credit allocation as its resource" do
          result = execute_graphql(
            current_user: membership.user,
            current_organization: organization,
            permissions: required_permission,
            query:,
            variables: {activityLogId: clickhouse_activity_log.activity_id}
          )

          expect(result["errors"]).to be_nil
          expect(result["data"]["activityLog"]).to eq(
            "activityId" => clickhouse_activity_log.activity_id,
            "resource" => {"__typename" => "WalletCreditAllocation", "id" => resource.id, "walletId" => resource.plan_wallet_id}
          )
        end
      end

      context "with a contract wallet credit allocation" do
        let(:resource) { create(:catalog_wallet_credit_allocation, organization:) }
        let(:activity_type) { "contract_wallet_credit_allocation.created" }

        it "returns the credit allocation as its resource" do
          result = execute_graphql(
            current_user: membership.user,
            current_organization: organization,
            permissions: required_permission,
            query:,
            variables: {activityLogId: clickhouse_activity_log.activity_id}
          )

          expect(result["errors"]).to be_nil
          expect(result["data"]["activityLog"]).to eq(
            "activityId" => clickhouse_activity_log.activity_id,
            "resource" => {"__typename" => "WalletCreditAllocation", "id" => resource.id, "walletId" => resource.catalog_wallet_id}
          )
        end
      end

      context "without the catalog_wallets flag" do
        let(:feature_flags) { %w[product_catalog] }

        {
          plan_wallet: "plan_wallet.created",
          catalog_wallet: "contract_wallet.created",
          plan_wallet_credit_allocation: "plan_wallet_credit_allocation.created",
          catalog_wallet_credit_allocation: "contract_wallet_credit_allocation.created"
        }.each do |factory, type|
          context "with a #{factory} resource" do
            let(:resource) { create(factory, organization:) }
            let(:activity_type) { type }

            it "returns no resource, as the wallet queries answer feature_unavailable" do
              result = execute_graphql(
                current_user: membership.user,
                current_organization: organization,
                permissions: required_permission,
                query:,
                variables: {activityLogId: clickhouse_activity_log.activity_id}
              )

              expect(result["errors"]).to be_nil
              expect(result["data"]["activityLog"]).to eq(
                "activityId" => clickhouse_activity_log.activity_id,
                "resource" => nil
              )
            end
          end
        end
      end
    end

    context "when activity log is not found" do
      it "returns an error" do
        result = execute_graphql(
          current_user: membership.user,
          current_organization: organization,
          permissions: required_permission,
          query:,
          variables: {activityLogId: "invalid"}
        )

        expect_graphql_error(result:, message: "Resource not found")
      end
    end
  end
end
