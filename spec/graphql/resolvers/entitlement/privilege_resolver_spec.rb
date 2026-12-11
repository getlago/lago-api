# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::Entitlement::PrivilegeResolver, :premium do
  subject { execute_query(query:, variables:) }

  let_it_be(:organization) { create_default(:organization) }
  let(:required_permission) { "features:view" }
  let(:query) do
    <<~GQL
      query($privilegeId: ID!) {
        privilege(id: $privilegeId) {
          id
          code
          name
          valueType
          config { selectOptions }
        }
      }
    GQL
  end
  let(:variables) { {privilegeId: privilege.id} }
  let(:feature) { create(:feature, organization:) }
  let(:privilege) { create(:privilege, :select_type, feature:, name: "Plan seats") }

  before do
    privilege
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "features:view"

  it "returns a single privilege" do
    expect(subject["data"]["privilege"]).to eq(
      "id" => privilege.id,
      "code" => "opt",
      "name" => "Plan seats",
      "valueType" => "select",
      "config" => {"selectOptions" => ["option1", "option2", "option3"]}
    )
  end

  context "when privilege is not found" do
    let(:variables) { {privilegeId: SecureRandom.uuid} }

    it "returns an error" do
      expect_graphql_error(result: subject, message: "Resource not found")
    end
  end

  context "when privilege is discarded" do
    before { privilege.discard! }

    it "returns an error" do
      expect_graphql_error(result: subject, message: "Resource not found")
    end
  end

  context "when privilege belongs to another organization" do
    let(:feature) { create(:feature, organization: create(:organization)) }

    it "returns an error" do
      expect_graphql_error(result: subject, message: "Resource not found")
    end
  end
end
