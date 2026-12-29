# frozen_string_literal: true

require "rails_helper"

module RequiredOrganizationSpec
  class ThingType < Types::BaseObject
    field :name, String, null: false
    field :count, Integer
  end

  class RenameThingMutation < Mutations::BaseMutation
    include RequiredOrganization

    graphql_name "RenameThing"
    argument :new_name, String, required: true
    type ThingType

    def resolve(**args)
      {name: args[:new_name], count: 1}
    end
  end

  class ThingsMutationType < Types::BaseObject
    field :renameThing, mutation: RenameThingMutation
  end

  class TestApiSchema < LagoApiSchema
    mutation(ThingsMutationType)
  end
end

RSpec.describe RequiredOrganization do
  let(:mutation) do
    <<-GQL
      mutation($input: RenameThingInput!) {
        renameThing(input: $input) {
          name
        }
      }
    GQL
  end

  context "with a current organization and a member" do
    it "renames the thing" do
      membership = create(:membership)

      result = RequiredOrganizationSpec::TestApiSchema.execute(
        mutation,
        variables: {input: {newName: "new name"}},
        context: {current_user: membership.user, current_organization: membership.organization, current_membership: membership}
      )

      expect(result["data"]["renameThing"]["name"]).to eq "new name"
    end
  end

  context "without a current organization" do
    it "returns an error" do
      result = RequiredOrganizationSpec::TestApiSchema.execute(
        mutation,
        variables: {input: {newName: "new name"}},
        context: {current_user: create(:user), permissions: Permission.permissions_hash(:admin)}
      )

      partial_error = {
        "message" => "Missing organization id",
        "extensions" => {"status" => :forbidden, "code" => "forbidden"}
      }

      expect(result["errors"]).to include hash_including(partial_error)
    end
  end

  context "without a current organization but the current is not a member" do
    it "returns an error" do
      membership = create(:membership)

      result = RequiredOrganizationSpec::TestApiSchema.execute(
        mutation,
        variables: {input: {newName: "new name"}},
        context: {current_user: membership.user, current_membership: membership, current_organization: create(:organization)}
      )

      partial_error = {
        "message" => "Not in organization",
        "extensions" => {"status" => :forbidden, "code" => "forbidden"}
      }

      expect(result["errors"]).to include hash_including(partial_error)
    end
  end

  context "when a current membership is not set in context" do
    it "returns an error" do
      result = RequiredOrganizationSpec::TestApiSchema.execute(
        mutation,
        variables: {input: {newName: "new name"}},
        context: {current_user: create(:user), current_organization: create(:organization)}
      )

      partial_error = {
        "message" => "Missing membership",
        "extensions" => {"status" => :forbidden, "code" => "forbidden"}
      }

      expect(result["errors"]).to include hash_including(partial_error)
    end
  end

  context "with a self-serve production organization waiting for a payment method" do
    include_context "with self-serve enabled"

    let(:organization) { create(:organization, :self_serve, activation_status: "pending_payment_method") }
    let(:membership) { create(:membership, organization:) }

    let(:result) do
      RequiredOrganizationSpec::TestApiSchema.execute(
        mutation,
        variables: {input: {newName: "new name"}},
        context: {current_user: membership.user, current_organization: organization, current_membership: membership}
      )
    end

    it "refuses the operation" do
      expect(result["data"]["renameThing"]).to be_nil
      expect(result["errors"]).to include hash_including(
        "message" => "forbidden",
        "extensions" => {"status" => 403, "code" => "organization_inactive"}
      )
    end

    context "with self-serve disabled" do
      let(:self_serve_env) { super().merge("LAGO_SELF_SERVE_ENABLED" => "false") }

      it "runs the operation, as the organization counts as active" do
        expect(result["data"]["renameThing"]["name"]).to eq("new name")
      end
    end

    context "with its sandbox as the current organization" do
      let(:sandbox) { create(:organization, :self_serve, :sandbox, production_organization: organization) }
      let(:membership) { create(:membership, organization: sandbox) }

      let(:result) do
        RequiredOrganizationSpec::TestApiSchema.execute(
          mutation,
          variables: {input: {newName: "new name"}},
          context: {current_user: membership.user, current_organization: sandbox, current_membership: membership}
        )
      end

      it "runs the operation, as the sandbox stays open" do
        expect(result["data"]["renameThing"]["name"]).to eq("new name")
      end
    end
  end

  context "with an organization pending deletion" do
    let(:organization) { create(:organization, deletion_requested_at: Time.current) }
    let(:membership) { create(:membership, organization:) }

    let(:result) do
      RequiredOrganizationSpec::TestApiSchema.execute(
        mutation,
        variables: {input: {newName: "new name"}},
        context: {current_user: membership.user, current_organization: organization, current_membership: membership}
      )
    end

    it "refuses the operation" do
      expect(result["data"]["renameThing"]).to be_nil
      expect(result["errors"]).to include hash_including(
        "message" => "forbidden",
        "extensions" => {"status" => 403, "code" => "organization_pending_deletion"}
      )
    end
  end
end
