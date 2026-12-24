# frozen_string_literal: true

require "rails_helper"

describe "Override the entitlements of a contract through API v2" do
  let(:organization) { create(:organization, feature_flags: ["product_catalog"], webhook_url:) }
  let(:webhook_url) { "https://webhooks.example.com/lago" }
  let(:webhooks_sent) { [] }

  before do
    stub_request(:post, webhook_url).with do |request|
      webhooks_sent << JSON.parse(request.body).with_indifferent_access
      true
    end.and_return(status: 200)

    create_or_update_customer({external_id: "cust", currency: "USD"})

    create_feature("seats", [{code: "max", value_type: "integer"}, {code: "admins", value_type: "integer"}])
    create_feature("sso", [{code: "domains", value_type: "string"}])
    create_feature("storage", [{code: "tier", value_type: "select", config: {select_options: %w[small large]}}])

    api_call { post_with_token(organization, "/api/v2/plans", {plan: {name: "Pro", code: "pro", currency: "USD"}}) }
    grant_plan_feature("seats", {max: 10, admins: 2})
    grant_plan_feature("sso", {domains: "a.com"})

    api_call do
      post_with_token(organization, "/api/v2/contracts", {contract: {
        external_id: "ctr", code: "default", external_customer_id: "cust", plan_code: "pro", started_at: Time.current.iso8601
      }})
    end
  end

  def create_feature(code, privileges)
    api_call { post_with_token(organization, "/api/v1/features", {feature: {code:, name: code.titleize, privileges:}}) }
  end

  def entitlement_params(feature_code, values)
    {entitlement: {feature_code:, values: values.map { |privilege_code, value| {privilege_code:, value:} }}}
  end

  def grant_plan_feature(code, values)
    api_call { post_with_token(organization, "/api/v2/plans/pro/entitlements", entitlement_params(code, values)) }
  end

  def set_plan_value(code, privilege_code, value)
    api_call { put_with_token(organization, "/api/v2/plans/pro/entitlements/#{code}/values/#{privilege_code}", {value:}) }
  end

  def grant_contract_feature(code, values)
    api_call { post_with_token(organization, "/api/v2/contracts/ctr/entitlements", entitlement_params(code, values)) }
  end

  # A null value removes the plan value for the contract.
  def set_contract_value(code, privilege_code, value, **)
    api_call(**) { put_with_token(organization, "/api/v2/contracts/ctr/entitlements/#{code}/values/#{privilege_code}", {value:}) }
  end

  def reset_contract_value(code, privilege_code)
    api_call { delete_with_token(organization, "/api/v2/contracts/ctr/entitlements/#{code}/values/#{privilege_code}") }
  end

  def remove_contract_feature(code)
    api_call { delete_with_token(organization, "/api/v2/contracts/ctr/entitlements/#{code}") }
  end

  # Each effective entitlement of the contract: {feature => [feature source, {privilege => [value, plan value, source]}]}.
  def contract_entitlements
    json = api_call { get_with_token(organization, "/api/v2/contracts/ctr/entitlements") }

    json[:contract_entitlements].to_h do |entitlement|
      privileges = entitlement[:values].to_h { [it[:privilege_code], [it[:value], it[:plan_value], it[:source]]] }
      [entitlement[:feature_code], [entitlement[:source], privileges]]
    end
  end

  # The values of the catalog plan itself, which no contract write may change.
  def plan_values
    json = api_call { get_with_token(organization, "/api/v2/plans/pro/entitlements") }

    json[:plan_entitlements].to_h do |entitlement|
      [entitlement[:feature_code], entitlement[:values].to_h { [it[:privilege_code], it[:value]] }]
    end
  end

  it "overrides, removes and restores plan entitlements, and adds contract-only ones" do
    plan_only = {"seats" => {"max" => 10, "admins" => 2}, "sso" => {"domains" => "a.com"}}

    # The contract starts with the catalog plan entitlements.
    expect(contract_entitlements).to eq(
      "seats" => ["plan", {"max" => [10, 10, "plan"], "admins" => [2, 2, "plan"]}],
      "sso" => ["plan", {"domains" => ["a.com", "a.com", "plan"]}]
    )

    # Override one privilege: the other keeps the plan value.
    set_contract_value("seats", "max", 50)
    expect(contract_entitlements["seats"]).to eq(["plan", {"max" => [50, 10, "contract"], "admins" => [2, 2, "plan"]}])

    # Reset the override: the plan value applies again.
    reset_contract_value("seats", "max")
    expect(contract_entitlements["seats"]).to eq(["plan", {"max" => [10, 10, "plan"], "admins" => [2, 2, "plan"]}])
    expect(Entitlement::Entitlement.where(contract: Contract.find_by!(external_id: "ctr"))).to be_empty

    # An invalid privilege value is refused and changes nothing.
    set_contract_value("seats", "max", "many", raise_on_error: false, perform_jobs: false)
    expect(response).to have_http_status(:unprocessable_content)
    expect(contract_entitlements["seats"]).to eq(["plan", {"max" => [10, 10, "plan"], "admins" => [2, 2, "plan"]}])

    # Remove one privilege of a plan feature, then the whole other feature.
    set_contract_value("seats", "admins", nil)
    remove_contract_feature("sso")
    # The removed plan value stays listed with a null value; the removed feature leaves the list.
    expect(contract_entitlements).to eq("seats" => ["plan", {"max" => [10, 10, "plan"], "admins" => [nil, 2, "contract"]}])

    # Setting a removed privilege, or granting a removed feature, brings it back.
    set_contract_value("seats", "admins", 5)
    grant_contract_feature("sso", {domains: "b.com"})
    expect(contract_entitlements).to eq(
      "seats" => ["plan", {"max" => [10, 10, "plan"], "admins" => [5, 2, "contract"]}],
      "sso" => ["plan", {"domains" => ["b.com", "a.com", "contract"]}]
    )

    # A privilege added to the feature later has no value until the contract sets one.
    api_call { post_with_token(organization, "/api/v2/features/seats/privileges", {privilege: {code: "viewers", value_type: "integer"}}) }
    expect(contract_entitlements["seats"]).to eq(["plan", {"max" => [10, 10, "plan"], "admins" => [5, 2, "contract"]}])

    set_contract_value("seats", "viewers", 3)
    expect(contract_entitlements["seats"]).to eq(
      ["plan", {"max" => [10, 10, "plan"], "admins" => [5, 2, "contract"], "viewers" => [3, nil, "contract"]}]
    )

    # A feature the plan does not grant is added to the contract only.
    grant_contract_feature("storage", {tier: "large"})
    expect(contract_entitlements["storage"]).to eq(["contract", {"tier" => ["large", nil, "contract"]}])

    # A later plan change reaches the values the contract does not override.
    set_plan_value("seats", "max", 20)
    set_plan_value("seats", "admins", 4)
    expect(contract_entitlements["seats"]).to eq(
      ["plan", {"max" => [20, 20, "plan"], "admins" => [5, 4, "contract"], "viewers" => [3, nil, "contract"]}]
    )

    # Removing a contract-only feature deletes it, and the catalog plan never changed through the contract.
    remove_contract_feature("storage")
    expect(contract_entitlements.keys).to match_array(%w[seats sso])
    expect(plan_values).to eq(plan_only.merge("seats" => {"max" => 20, "admins" => 4}))
  end

  describe "the same changes through REST and GraphQL" do
    include GraphQLHelper

    let(:membership) { create(:membership, organization:) }

    before do
      api_call do
        post_with_token(organization, "/api/v2/contracts", {contract: {
          external_id: "ctr_gql", code: "default", external_customer_id: "cust", plan_code: "pro", started_at: Time.current.iso8601
        }})
      end
      webhooks_sent.clear
    end

    def graphql_mutation(name, privileges_by_feature)
      feature_code, privileges = privileges_by_feature.first
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: "contracts:update",
        query: <<~GQL,
          mutation($input: #{name.camelize}Input!) {
            #{name.camelize(:lower)}(input: $input) { code }
          }
        GQL
        variables: {input: {
          contractId: Contract.find_by!(external_id: "ctr_gql").id,
          entitlement: {featureCode: feature_code, privileges: privileges.map { |code, value| {privilegeCode: code.to_s, value: value&.to_s} }}
        }}
      )
      expect(result["errors"]).to be_nil
      perform_all_enqueued_jobs
    end

    # Sets the whole value set of one feature: a privilege left out goes back to the plan value.
    def update_through_graphql(feature_code, privileges)
      graphql_mutation("update_contract_entitlement", feature_code => privileges)
    end

    def grant_through_graphql(feature_code, privileges)
      graphql_mutation("create_contract_entitlement", feature_code => privileges)
    end

    def rendered(external_id)
      json = api_call { get_with_token(organization, "/api/v2/contracts/#{external_id}/entitlements") }
      json[:contract_entitlements].map { it.except(:lago_contract_id) }
    end

    # The contract entitlement webhooks sent since the last call, per contract.
    def entitlement_webhooks
      sent = webhooks_sent.select { it[:webhook_type].start_with?("contract_entitlement.") }
      webhooks_sent.clear

      %w[ctr ctr_gql].index_with do |external_id|
        contract_id = Contract.find_by!(external_id:).id
        sent.select { it[:contract_entitlement][:lago_contract_id] == contract_id }.map { it[:webhook_type] }
      end
    end

    def expect_same_contracts(webhook_types)
      expect(rendered("ctr_gql")).to eq(rendered("ctr"))
      expect(entitlement_webhooks).to eq("ctr" => webhook_types, "ctr_gql" => webhook_types)
    end

    it "gives the same contract entitlements and sends the same webhooks" do
      # Pin a value.
      set_contract_value("seats", "max", 50)
      update_through_graphql("seats", {max: 50})
      expect_same_contracts(["contract_entitlement.updated"])
      expect(contract_entitlements["seats"]).to eq(["plan", {"max" => [50, 10, "contract"], "admins" => [2, 2, "plan"]}])

      # Pin a value equal to the plan value.
      set_contract_value("seats", "admins", 2)
      update_through_graphql("seats", {max: 50, admins: 2})
      expect_same_contracts(["contract_entitlement.updated"])
      expect(contract_entitlements["seats"]).to eq(["plan", {"max" => [50, 10, "contract"], "admins" => [2, 2, "contract"]}])

      # Remove a plan value.
      set_contract_value("seats", "admins", nil)
      update_through_graphql("seats", {max: 50, admins: nil})
      expect_same_contracts(["contract_entitlement.updated"])
      expect(contract_entitlements["seats"]).to eq(["plan", {"max" => [50, 10, "contract"], "admins" => [nil, 2, "contract"]}])

      # Removing it again changes nothing and sends nothing. REST answers not found on the removed privilege.
      set_contract_value("seats", "admins", nil, raise_on_error: false)
      expect(response).to have_http_status(:not_found)
      update_through_graphql("seats", {max: 50, admins: nil})
      expect_same_contracts([])

      # Reset a pinned value: REST deletes it, GraphQL leaves it out.
      reset_contract_value("seats", "max")
      update_through_graphql("seats", {admins: nil})
      expect_same_contracts(["contract_entitlement.updated"])
      expect(contract_entitlements["seats"]).to eq(["plan", {"max" => [10, 10, "plan"], "admins" => [nil, 2, "contract"]}])

      # Grant a feature the plan lacks.
      grant_contract_feature("storage", {tier: "large"})
      grant_through_graphql("storage", {tier: "large"})
      expect_same_contracts(["contract_entitlement.created"])
      expect(contract_entitlements["storage"]).to eq(["contract", {"tier" => ["large", nil, "contract"]}])

      # Pin a value again, then change the plan: the pinned value stays, an unpinned one follows the plan.
      set_contract_value("seats", "max", 30)
      update_through_graphql("seats", {max: 30, admins: nil})
      expect_same_contracts(["contract_entitlement.updated"])

      set_plan_value("seats", "max", 20)
      set_plan_value("sso", "domains", "c.com")
      expect(rendered("ctr_gql")).to eq(rendered("ctr"))
      expect(contract_entitlements.slice("seats", "sso")).to eq(
        "seats" => ["plan", {"max" => [30, 20, "contract"], "admins" => [nil, 2, "contract"]}],
        "sso" => ["plan", {"domains" => ["c.com", "c.com", "plan"]}]
      )
    end

    it "returns a pinned and a removed plan value to the plan with an empty privilege list" do
      set_contract_value("seats", "admins", 5)
      set_contract_value("seats", "max", nil)
      update_through_graphql("seats", {admins: 5, max: nil})
      expect(rendered("ctr_gql")).to eq(rendered("ctr"))
      # REST sends one webhook per value written, GraphQL one for the whole value set.
      expect(entitlement_webhooks).to eq(
        "ctr" => ["contract_entitlement.updated"] * 2, "ctr_gql" => ["contract_entitlement.updated"]
      )
      expect(contract_entitlements["seats"]).to eq(["plan", {"max" => [nil, 10, "contract"], "admins" => [5, 2, "contract"]}])

      reset_contract_value("seats", "admins")
      reset_contract_value("seats", "max")
      update_through_graphql("seats", {})
      expect(rendered("ctr_gql")).to eq(rendered("ctr"))
      expect(rendered("ctr_gql").find { it[:feature_code] == "seats" }).to eq(
        "feature_code" => "seats", "source" => "plan", "values" => [
          {"privilege_code" => "admins", "value" => 2, "plan_value" => 2, "source" => "plan"},
          {"privilege_code" => "max", "value" => 10, "plan_value" => 10, "source" => "plan"}
        ]
      )
    end
  end
end
