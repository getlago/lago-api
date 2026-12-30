# frozen_string_literal: true

require "rails_helper"

describe "Override the entitlements of a contract through API v2" do
  let(:organization) { create(:organization, feature_flags: ["product_catalog"], webhook_url: nil) }
  let(:started_at) { Time.current }

  before do
    create_or_update_customer({external_id: "cust", currency: "USD"})

    create_feature("seats", [{code: "max", value_type: "integer"}, {code: "admins", value_type: "integer"}])
    create_feature("sso", [{code: "domains", value_type: "string"}])
    create_feature("storage", [{code: "tier", value_type: "select", config: {select_options: %w[small large]}}])

    api_call { post_with_token(organization, "/api/v2/plans", {plan: {name: "Pro", code: "pro", currency: "USD"}}) }
    grant_plan_feature("seats", {max: 10, admins: 2})
    grant_plan_feature("sso", {domains: "a.com"})

    api_call do
      post_with_token(organization, "/api/v2/contracts", {contract: {
        external_id: "ctr", code: "default", external_customer_id: "cust", plan_code: "pro", started_at: started_at.iso8601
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

  def update_contract(params)
    api_call { put_with_token(organization, "/api/v2/contracts/ctr", {contract: params}) }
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

  context "when the contract has not started" do
    let(:started_at) { 1.month.from_now }

    it "keeps its entitlements while it does not follow its plan, and takes the plan's once it follows it again" do
      set_contract_value("seats", "max", 50)
      remove_contract_feature("sso")

      # The contract gets its own copy of what it had: nothing it grants changes.
      update_contract({sync_from_plan: false})
      own_seats = {"seats" => ["contract", {"max" => [50, nil, "contract"], "admins" => [2, nil, "contract"]}]}
      expect(contract_entitlements).to eq(own_seats)

      # A plan change doesn't reach it.
      set_plan_value("seats", "max", 20)
      set_plan_value("seats", "admins", 4)
      expect(contract_entitlements).to eq(own_seats)

      # Following the plan again drops the overrides and the removal.
      update_contract({sync_from_plan: true})
      expect(contract_entitlements).to eq(
        "seats" => ["plan", {"max" => [20, 20, "plan"], "admins" => [4, 4, "plan"]}],
        "sso" => ["plan", {"domains" => ["a.com", "a.com", "plan"]}]
      )
    end
  end
end
