# frozen_string_literal: true

require "rails_helper"

RSpec.describe Utils::Entitlement do
  subject(:utils_entitlement) { described_class }

  describe ".privileges_param_invalid?" do
    subject(:invalid) { utils_entitlement.privileges_param_invalid?(privileges_params) }

    context "when privileges params are blank" do
      let(:privileges_params) { {} }

      it { expect(invalid).to be(false) }
    end

    context "when privileges params are nil" do
      let(:privileges_params) { nil }

      it { expect(invalid).to be(false) }
    end

    context "when privileges params are an array" do
      let(:privileges_params) { [{code: "max"}] }

      it { expect(invalid).to be(false) }
    end

    context "when privileges params are a single object" do
      let(:privileges_params) { {code: "max"} }

      it { expect(invalid).to be(true) }
    end

    context "when privileges params are keyed by index" do
      let(:privileges_params) { {"0" => {code: "max"}} }

      it { expect(invalid).to be(true) }
    end
  end

  describe ".duplicated_privilege_code_index" do
    subject(:index) { utils_entitlement.duplicated_privilege_code_index(privileges_params) }

    context "when privileges params are nil" do
      let(:privileges_params) { nil }

      it { expect(index).to be_nil }
    end

    context "when privileges params are empty" do
      let(:privileges_params) { [] }

      it { expect(index).to be_nil }
    end

    context "when codes are distinct" do
      let(:privileges_params) { [{code: "a"}, {code: "b"}] }

      it { expect(index).to be_nil }
    end

    context "when a later code is equal to an earlier one once stripped" do
      let(:privileges_params) { [{code: "a"}, {code: "b"}, {code: " a "}] }

      it { expect(index).to eq(2) }
    end

    context "when several codes are blank" do
      let(:privileges_params) { [{code: ""}, {code: "  "}, {code: "a"}] }

      it { expect(index).to eq(1) }

      context "with skip_blank" do
        subject(:index) { utils_entitlement.duplicated_privilege_code_index(privileges_params, skip_blank: true) }

        it { expect(index).to be_nil }

        context "when a later code is equal to an earlier one" do
          let(:privileges_params) { [{code: ""}, {}, {code: "a"}, {code: " a"}] }

          it { expect(index).to eq(3) }
        end
      end
    end
  end

  describe ".non_string_privilege_code_index" do
    subject(:index) { utils_entitlement.non_string_privilege_code_index(privileges_params) }

    context "when privileges params are nil" do
      let(:privileges_params) { nil }

      it { expect(index).to be_nil }
    end

    context "when privileges params are empty" do
      let(:privileges_params) { [] }

      it { expect(index).to be_nil }
    end

    context "when codes are strings or symbols" do
      let(:privileges_params) { [{code: "a"}, {code: :b}] }

      it { expect(index).to be_nil }
    end

    context "when codes are blank" do
      let(:privileges_params) { [{code: nil}, {code: ""}, {code: " "}, {code: false}, {}] }

      it { expect(index).to be_nil }
    end

    context "when codes are an empty list or an empty object" do
      let(:privileges_params) { [{code: []}, {code: {}}] }

      it { expect(index).to be_nil }
    end

    context "when codes are not strings" do
      let(:privileges_params) { [{code: "a"}, {code: 1.5}, {code: 2}] }

      it { expect(index).to eq(1) }
    end

    context "when a code is true" do
      let(:privileges_params) { [{code: "a"}, {code: true}] }

      it { expect(index).to eq(1) }
    end
  end

  describe ".privilege_config" do
    it "keeps the select_options of a select privilege only" do
      expect(utils_entitlement.privilege_config("select", %w[pro basic])).to eq("select_options" => %w[pro basic])
      expect(utils_entitlement.privilege_config("select", nil)).to eq("select_options" => nil)
      expect(utils_entitlement.privilege_config("string", %w[pro])).to eq({})
      expect(utils_entitlement.privilege_config(nil, nil)).to eq({})
    end
  end

  describe ".privilege_code_is_duplicated?" do
    subject(:duplicated) { utils_entitlement.privilege_code_is_duplicated?(privileges_params) }

    context "when privileges params are blank" do
      let(:privileges_params) { nil }

      it { expect(duplicated).to be(false) }
    end

    context "when codes are distinct" do
      let(:privileges_params) { [{code: "max"}, {code: "min"}] }

      it { expect(duplicated).to be(false) }
    end

    context "when a code is not a string" do
      let(:privileges_params) { [{code: nil}, {code: "max"}] }

      it { expect(duplicated).to be(false) }
    end

    context "when two codes are equal" do
      let(:privileges_params) { [{code: "max"}, {code: "max"}] }

      it { expect(duplicated).to be(true) }
    end

    context "when two codes are equal once stripped" do
      let(:privileges_params) { [{code: "max"}, {code: " max "}] }

      it { expect(duplicated).to be(true) }
    end
  end

  describe ".stripped_code" do
    it "strips a string and keeps any other value" do
      expect(utils_entitlement.stripped_code(" max ")).to eq("max")
      expect(utils_entitlement.stripped_code(nil)).to be_nil
      expect(utils_entitlement.stripped_code(1)).to eq(1)
    end
  end

  describe ".cast_value" do
    context "when value is blank" do
      it "returns nil for empty string" do
        expect(utils_entitlement.cast_value("", "integer")).to eq 0
      end

      it "returns nil for nil" do
        expect(utils_entitlement.cast_value(nil, "integer")).to be_nil
      end
    end

    context "when type is integer" do
      it "casts string to integer" do
        expect(utils_entitlement.cast_value("42", "integer")).to eq(42)
      end

      it "casts float string to integer" do
        expect(utils_entitlement.cast_value("42.5", "integer")).to eq(42)
      end
    end

    context "when type is boolean" do
      it "casts true string to boolean" do
        expect(utils_entitlement.cast_value("true", "boolean")).to be(true)
      end

      it "casts false string to boolean" do
        expect(utils_entitlement.cast_value("false", "boolean")).to be(false)
      end

      it "casts false to boolean" do
        expect(utils_entitlement.cast_value(false, "boolean")).to be(false)
      end

      it "casts 1 to boolean" do
        expect(utils_entitlement.cast_value("1", "boolean")).to be(true)
      end

      it "casts 0 to boolean" do
        expect(utils_entitlement.cast_value("0", "boolean")).to be(false)
      end
    end

    context "when type is string or unknown" do
      it "returns value as-is for string type" do
        expect(utils_entitlement.cast_value("hello", "string")).to eq("hello")
      end

      it "returns value as-is for unknown type" do
        expect(utils_entitlement.cast_value("hello", "unknown")).to eq("hello")
      end
    end
  end

  describe ".same_value?" do
    it do
      expect(utils_entitlement.same_value?("boolean", "t", true)).to eq true
      expect(utils_entitlement.same_value?("boolean", "t", "true")).to eq true
      expect(utils_entitlement.same_value?("boolean", "t", 1)).to eq true
      expect(utils_entitlement.same_value?("boolean", "t", "1")).to eq true
      expect(utils_entitlement.same_value?("boolean", "f", false)).to eq true
      expect(utils_entitlement.same_value?("boolean", "f", "false")).to eq true
      expect(utils_entitlement.same_value?("boolean", "f", 0)).to eq true
      expect(utils_entitlement.same_value?("boolean", "f", "0")).to eq true

      expect(utils_entitlement.same_value?("integer", "1", 1)).to eq true
      expect(utils_entitlement.same_value?("integer", "any", "0")).to eq true

      expect(utils_entitlement.same_value?("string", "str", "str")).to eq true
      expect(utils_entitlement.same_value?("string", "str", "str2")).to eq false

      # Notice that the same values with "boolean" would be considered equal
      expect(utils_entitlement.same_value?("string", "f", "0")).to eq false
    end
  end

  describe ".convert_gql_input_to_params" do
    context "when entitlements array is empty" do
      it "returns an empty hash" do
        result = utils_entitlement.convert_gql_input_to_params([])
        expect(result).to eq({})
      end
    end

    context "when multiple entitlements are provided" do
      let(:entitlement1) do
        instance_double(::Types::Entitlement::EntitlementInput,
          feature_code: "seats",
          privileges: [
            instance_double(::Types::Entitlement::EntitlementPrivilegeInput, privilege_code: "max_seats", value: 50)
          ])
      end
      let(:entitlement2) do
        instance_double(::Types::Entitlement::EntitlementInput,
          feature_code: "storage",
          privileges: [
            instance_double(::Types::Entitlement::EntitlementPrivilegeInput, privilege_code: "limit", value: "1TB"),
            instance_double(::Types::Entitlement::EntitlementPrivilegeInput, privilege_code: "enabled", value: false)
          ])
      end
      let(:entitlement3) do
        instance_double(::Types::Entitlement::EntitlementInput,
          feature_code: "api_access",
          privileges: [])
      end

      it "returns hash with all entitlements mapped correctly" do
        result = utils_entitlement.convert_gql_input_to_params([entitlement1, entitlement2, entitlement3])
        expect(result).to eq({
          "seats" => {
            "max_seats" => 50
          },
          "storage" => {
            "limit" => "1TB",
            "enabled" => false
          },
          "api_access" => {}
        })
      end
    end
  end
end
