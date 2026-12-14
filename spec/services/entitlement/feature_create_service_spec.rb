# frozen_string_literal: true

require "rails_helper"

RSpec.describe Entitlement::FeatureCreateService do
  subject { described_class.call(organization:, params:) }

  let_it_be(:organization) { create(:organization) }
  let(:params) do
    {
      code: "seats",
      name: "Number of seats",
      description: "Number of users of the account",
      privileges: [
        {code: "max_admins", value_type: "integer"},
        {code: "max", name: "Maximum", value_type: "integer"}
      ]
    }
  end

  describe "#call", :premium do
    [["a number", 123], ["a boolean", true]].each do |label, code|
      context "when the code is #{label}" do
        let(:params) { {code:} }

        it "returns a validation failure and creates nothing" do
          expect { subject }.not_to change(Entitlement::Feature, :count)

          expect(subject).to be_failure
          expect(subject.error.messages).to eq({code: ["value_is_invalid"]})
        end
      end
    end

    it "creates a feature with the provided attributes" do
      expect { subject }.to change(Entitlement::Feature, :count).by(1)

      result = subject
      expect(result).to be_success
      expect(result.feature.code).to eq("seats")
      expect(result.feature.name).to eq("Number of seats")
      expect(result.feature.description).to eq("Number of users of the account")
      expect(result.feature.organization).to eq(organization)
    end

    it "trims code" do
      params[:code] = "  seats  "
      params[:privileges] = [{code: "  test "}]
      result = subject
      expect(result.feature.code).to eq "seats"
      expect(result.feature.privileges.sole.code).to eq "test"
    end

    it "produces an activity log" do
      result = subject
      expect(Utils::ActivityLog).to have_produced("feature.created").after_commit.with(result.feature)
    end

    it "sends feature.created webhook" do
      expect { subject }.to have_enqueued_job_after_commit(SendWebhookJob).with("feature.created", instance_of(Entitlement::Feature))
    end

    it "creates privileges for the feature" do
      expect { subject }.to change(Entitlement::Privilege, :count).by(2)

      result = subject
      expect(result).to be_success

      privileges = result.feature.privileges
      expect(privileges.count).to eq(2)

      max_admins_privilege = privileges.find_by(code: "max_admins")
      expect(max_admins_privilege.value_type).to eq("integer")
      expect(max_admins_privilege.name).to be_nil

      max_privilege = privileges.find_by(code: "max")
      expect(max_privilege.value_type).to eq("integer")
      expect(max_privilege.name).to eq("Maximum")
    end

    context "when organization is nil" do
      let(:organization) { nil }

      it "returns a not found failure" do
        result = subject

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("organization")
      end
    end

    context "when feature code is invalid" do
      let(:params) do
        {
          code: "", # Invalid empty code
          name: "Number of seats",
          description: "Number of users of the account"
        }
      end

      it "returns a validation failure" do
        result = subject

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:code]).to eq ["value_is_mandatory"]
      end
    end

    context "when feature code already exists" do
      before do
        create(:feature, organization:, code: "seats")
      end

      it "returns a validation failure" do
        result = subject

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:code]).to eq ["value_already_exist"]
      end
    end

    context "when privilege value_type is not set" do
      let(:params) do
        {
          code: "seats",
          name: "Number of seats",
          description: "Number of users of the account",
          privileges: [
            {code: "max_admins"}
          ]
        }
      end

      it "defaults to string" do
        result = subject

        expect(result).to be_success
        expect(result.feature.privileges.sole.value_type).to eq "string"
      end
    end

    context "when privilege code is duplicated" do
      let(:params) do
        {
          code: "seats",
          privileges: [
            {code: "max_admins"},
            {code: "max_admins"}
          ]
        }
      end

      it "returns a validation failure" do
        result = subject

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:"privilege.code"]).to eq ["value_is_duplicated"]
      end
    end

    context "when the codes of two privileges are blank" do
      let(:params) { {code: "seats", privileges: [{code: ""}, {code: " "}]} }

      it "returns value_is_duplicated on privilege.code and creates nothing" do
        expect { subject }
          .to not_change(Entitlement::Feature, :count)
          .and not_change(Entitlement::Privilege, :count)

        expect(subject).to be_failure
        expect(subject.error.messages).to eq({"privilege.code": ["value_is_duplicated"]})
      end
    end

    context "when two privilege codes are equal once stripped" do
      let(:params) { {code: "seats", privileges: [{code: "max"}, {code: " max "}]} }

      it "returns a validation failure and creates nothing" do
        result = subject

        expect(result).not_to be_success
        expect(result.error.messages[:"privilege.code"]).to eq ["value_is_duplicated"]
        expect(Entitlement::Feature.count).to eq(0)
        expect(Entitlement::Privilege.count).to eq(0)
      end
    end

    context "when two privilege codes are the same non-string" do
      let(:params) { {code: "seats", privileges: [{code: 1}, {code: 1}]} }

      it "returns value_is_duplicated on privilege.code and creates nothing" do
        expect { subject }
          .to not_change(Entitlement::Feature, :count)
          .and not_change(Entitlement::Privilege, :count)

        expect(subject).to be_failure
        expect(subject.error.messages).to eq({"privilege.code": ["value_is_duplicated"]})
      end
    end

    context "with 50 privileges" do
      let(:params) { {code: "seats", privileges: Array.new(50) { |i| {code: "privilege_#{i}"} }} }

      it "creates the feature with its 50 privileges" do
        result = subject

        expect(result).to be_success
        expect(result.feature.privileges.count).to eq(50)
      end
    end

    context "with 51 privileges" do
      let(:params) { {code: "seats", privileges: Array.new(51) { |i| {code: "privilege_#{i}"} }} }

      it "returns too_many_privileges and creates nothing" do
        expect { subject }
          .to not_change(Entitlement::Feature, :count)
          .and not_change(Entitlement::Privilege, :count)
          .and not_have_enqueued_job(SendWebhookJob)

        expect(subject).to be_failure
        expect(subject.error).to be_a(BaseService::ValidationFailure)
        expect(subject.error.messages).to eq({base: ["too_many_privileges"]})
        expect(subject.error.meta).to eq({base: {max_items: 50}})
      end
    end

    [
      ["a single object", {code: "seats", value_type: "boolean"}],
      ["an object with numeric keys", {"0" => {code: "a"}, "1" => {code: "b"}}]
    ].each do |label, privileges|
      context "when privileges is #{label}" do
        let(:params) { {code: "seats", privileges:} }

        it "returns value_is_invalid on privileges and creates nothing" do
          expect { subject }
            .to not_change(Entitlement::Feature, :count)
            .and not_change(Entitlement::Privilege, :count)
            .and not_have_enqueued_job(SendWebhookJob)

          expect(subject).to be_failure
          expect(subject.error).to be_a(BaseService::ValidationFailure)
          expect(subject.error.messages).to eq({privileges: ["value_is_invalid"]})
        end
      end
    end

    context "when privileges is an empty hash" do
      let(:params) { {code: "seats", privileges: {}} }

      it "creates the feature without privileges" do
        expect { subject }.to change(Entitlement::Feature, :count).by(1).and not_change(Entitlement::Privilege, :count)

        expect(subject).to be_success
      end
    end

    context "when privilege value_type is invalid" do
      let(:params) do
        {
          code: "seats",
          name: "Number of seats",
          description: "Number of users of the account",
          privileges: [
            {code: "max_admins", value_type: "invalid_type"}
          ]
        }
      end

      it "returns a validation failure" do
        result = subject

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:"privilege.value_type"]).to eq ["value_is_invalid"]
      end
    end

    context "when privilege code is invalid" do
      let(:params) do
        {
          code: "seats",
          name: "Number of seats",
          description: "Number of users of the account",
          privileges: [
            {value_type: "integer"} # Invalid empty code
          ]
        }
      end

      it "returns a validation failure" do
        result = subject

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:"privilege.code"]).to eq ["value_is_mandatory"]
      end
    end

    context "when feature has no privileges" do
      let(:params) do
        {
          code: "seats",
          name: "Number of seats",
          description: "Number of users of the account"
        }
      end

      it "creates a feature without privileges" do
        expect { subject }.to change(Entitlement::Feature, :count).by(1).and(not_change(Entitlement::Privilege, :count))

        result = subject
        expect(result).to be_success
        expect(result.feature.privileges).to be_empty
      end
    end

    context "when feature name and description, and privilege name are optional" do
      let(:params) do
        {
          code: "seats",
          privileges: [
            {code: "max_admins", value_type: "integer"}
          ]
        }
      end

      it "creates a feature with only required attributes" do
        expect { subject }.to change(Entitlement::Feature, :count).by(1)

        result = subject
        expect(result).to be_success
        expect(result.feature.code).to eq("seats")
        expect(result.feature.name).to be_nil
        expect(result.feature.description).to be_nil
      end
    end

    context "when privilege has config" do
      let(:params) do
        {
          code: "sso",
          privileges: [
            {
              code: "provider",
              name: "Provider Name",
              value_type: "select",
              config: {select_options: %w[okta ad google custom]}
            }
          ]
        }
      end

      it "creates privilege with config" do
        expect { subject }.to change(Entitlement::Privilege, :count).by(1)

        result = subject
        expect(result).to be_success

        privilege = result.feature.privileges.first
        expect(privilege.code).to eq("provider")
        expect(privilege.name).to eq("Provider Name")
        expect(privilege.value_type).to eq("select")
        expect(privilege.config).to eq({"select_options" => %w[okta ad google custom]})
      end
    end

    context "with indexed_errors: true" do
      subject(:result) { described_class.call(organization:, params:, indexed_errors: true) }

      shared_examples "an indexed validation failure" do |messages, meta = {}|
        it "returns the failure on the privilege fields and creates nothing" do
          expect { result }
            .to not_change(Entitlement::Feature, :count)
            .and not_change(Entitlement::Privilege, :count)
            .and not_have_enqueued_job(SendWebhookJob)

          expect(result).to be_failure
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages).to eq(messages)
          expect(result.error.meta).to eq(meta)
        end
      end

      it "creates the feature with its privileges" do
        expect { result }
          .to change(Entitlement::Feature, :count).by(1)
          .and change(Entitlement::Privilege, :count).by(2)

        expect(result).to be_success
        expect(result.feature.privileges.order(:code).pluck(:code, :name, :value_type)).to eq([
          ["max", "Maximum", "integer"],
          ["max_admins", nil, "integer"]
        ])
      end

      context "when the code of the second privilege is blank" do
        let(:params) { {code: "seats", privileges: [{code: "max", value_type: "integer"}, {code: "", value_type: "integer"}]} }

        include_examples "an indexed validation failure", {"privileges[1].code": ["value_is_mandatory"]}
      end

      context "when the codes of two privileges are blank" do
        let(:params) { {code: "seats", privileges: [{code: nil, value_type: "integer"}, {code: " ", value_type: "integer"}]} }

        include_examples "an indexed validation failure", {"privileges[0].code": ["value_is_mandatory"]}
      end

      context "when a privilege value_type is unknown" do
        let(:params) { {code: "seats", privileges: [{code: "max", value_type: "invalid_type"}]} }

        include_examples "an indexed validation failure", {"privileges[0].value_type": ["value_is_invalid"]}
      end

      context "when a privilege value_type is nil" do
        let(:params) { {code: "seats", privileges: [{code: "max", value_type: "integer"}, {code: "min", value_type: nil}]} }

        include_examples "an indexed validation failure", {"privileges[1].value_type": ["value_is_mandatory"]}
      end

      context "when a select privilege has nil select_options" do
        let(:params) { {code: "sso", privileges: [{code: "provider", value_type: "select", config: {select_options: nil}}]} }

        include_examples "an indexed validation failure", {"privileges[0].select_options": ["invalid_format"]}
      end

      context "when a select privilege has empty select_options" do
        let(:params) { {code: "sso", privileges: [{code: "provider", value_type: "select", config: {select_options: []}}]} }

        include_examples "an indexed validation failure", {"privileges[0].select_options": ["invalid_format"]}
      end

      context "when a privilege name is too long" do
        let(:params) { {code: "seats", privileges: [{code: "a"}, {code: "b", name: "a" * 256}]} }

        include_examples "an indexed validation failure",
          {"privileges[1].name": ["value_is_too_long"]},
          {"privileges[1].name": {max_length: 255}}
      end

      context "when a privilege code is repeated once stripped" do
        let(:params) { {code: "seats", privileges: [{code: "a"}, {code: "b"}, {code: " a "}]} }

        include_examples "an indexed validation failure", {"privileges[2].code": ["value_already_exist"]}
      end

      context "when two privileges have the same non-string code" do
        let(:params) { {code: "seats", privileges: [{code: 1}, {code: 1}]} }

        include_examples "an indexed validation failure", {"privileges[0].code": ["value_is_invalid"]}
      end

      context "when a non-string code sits between two equal string codes" do
        let(:params) { {code: "seats", privileges: [{code: "a"}, {code: 1}, {code: "a"}]} }

        include_examples "an indexed validation failure", {"privileges[1].code": ["value_is_invalid"]}
      end

      context "when a privilege has a non-string code and a non-string name" do
        let(:params) { {code: "seats", privileges: [{code: 1, name: 2}]} }

        include_examples "an indexed validation failure", {"privileges[0].code": ["value_is_invalid"]}
      end

      # false is blank, so the pre-check leaves it to the privilege model, which answers as before.
      context "when a privilege code is false" do
        let(:params) { {code: "seats", privileges: [{code: false}]} }

        include_examples "an indexed validation failure", {"privileges[0].code": ["value_is_invalid"]}
      end

      context "with 51 privileges" do
        let(:params) { {code: "seats", privileges: Array.new(51) { |i| {code: "privilege_#{i}"} }} }

        include_examples "an indexed validation failure", {privileges: ["too_many_privileges"]}, {privileges: {max_items: 50}}
      end

      context "when privileges is a single object" do
        let(:params) { {code: "seats", privileges: {code: "max"}} }

        include_examples "an indexed validation failure", {privileges: ["value_is_invalid"]}
      end

      context "when the feature code is blank" do
        let(:params) { {code: "", privileges: [{code: "max", value_type: "integer"}]} }

        include_examples "an indexed validation failure", {code: ["value_is_mandatory"]}
      end

      context "when the feature code already exists" do
        before { create(:feature, organization:, code: "seats") }

        it "returns value_already_exist on code" do
          expect(result).to be_failure
          expect(result.error.messages).to eq({code: ["value_already_exist"]})
        end
      end
    end
  end
end
