# frozen_string_literal: true

require "rails_helper"

describe X402::Connection do
  subject(:connection) { build(:x402_connection, organization:, networks:, payout_addresses:) }

  let(:organization) { create(:organization) }
  let(:networks) { ["eip155:84532"] }
  let(:payout_addresses) { {"evm" => evm_address} }
  let(:evm_address) { "0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed" }
  let(:svm_address) { "2wKupLR9q6wXYppw8Gr2NvWxKBUqm4PPJKkQfoxHDBg4" }

  it { expect(described_class).to be_soft_deletable }

  describe "enums" do
    it do
      expect(connection).to define_enum_for(:facilitator)
        .backed_by_column_of_type(:enum)
        .validating
        .with_values(coinbase_cdp: "coinbase_cdp")
      expect(connection).to define_enum_for(:asset)
        .backed_by_column_of_type(:enum)
        .validating
        .with_values(usdc: "usdc")
    end
  end

  describe "associations" do
    it do
      expect(connection).to belong_to(:organization)
      expect(connection).to have_many(:settlements).class_name("X402::Settlement").with_foreign_key(:x402_connection_id).inverse_of(:x402_connection)
    end
  end

  describe "validations" do
    it do
      expect(connection).to validate_presence_of(:code)
      expect(connection).to validate_presence_of(:name)
      expect(connection).to validate_presence_of(:networks)
      expect(connection).to validate_presence_of(:cdp_api_key_id)
      expect(connection).to validate_presence_of(:cdp_api_key_secret)
    end

    describe "code uniqueness" do
      let(:organization) { create(:organization) }
      let(:duplicate) { build(:x402_connection, organization:, code: "cdp") }

      context "when a kept connection of the organization holds the code" do
        before { create(:x402_connection, organization:, code: "cdp") }

        it "rejects the code" do
          expect(duplicate).not_to be_valid
          expect(duplicate.errors.where(:code, :taken)).to be_present
        end
      end

      context "when only a discarded connection holds the code" do
        before { create(:x402_connection, :discarded, organization:, code: "cdp") }

        it { expect(duplicate).to be_valid }
      end

      context "when another organization holds the code" do
        before { create(:x402_connection, code: "cdp") }

        it { expect(duplicate).to be_valid }
      end
    end

    describe "networks validation" do
      before { connection.valid? }

      context "with an unsupported network" do
        let(:networks) { ["eip155:1"] }

        it { expect(connection.errors.messages[:networks]).to eq(["value_is_invalid"]) }
      end

      context "with networks of mixed environments" do
        let(:networks) { ["eip155:8453", "eip155:84532"] }

        it { expect(connection.errors.messages[:networks]).to eq(["mixed_environments"]) }
      end

      context "with mainnet networks of both families" do
        let(:networks) { ["eip155:8453", "solana:5eykt4UsFv8P8NJdTREpY1vzqKqZKvdp"] }
        let(:payout_addresses) { {"evm" => evm_address, "svm" => svm_address} }

        it { expect(connection.errors.messages[:networks]).to eq(["environment_not_enabled"]) }

        context "with the mainnet flag" do
          let(:organization) { create(:organization, feature_flags: ["x402_mainnet"]) }

          it { expect(connection.errors).to be_empty }
        end

        context "with a sandbox holding the mainnet flag" do
          let(:organization) { create(:organization, :sandbox, feature_flags: ["x402_mainnet"]) }

          it { expect(connection.errors.messages[:networks]).to eq(["environment_not_enabled"]) }
        end
      end

      context "with a sandbox holding the mainnet flag" do
        let(:organization) { create(:organization, :sandbox, feature_flags: ["x402_mainnet"]) }

        it { expect(connection.errors).to be_empty }
      end

      context "with the mainnet flag" do
        let(:organization) { create(:organization, feature_flags: ["x402_mainnet"]) }

        it { expect(connection.errors.messages[:networks]).to eq(["environment_not_enabled"]) }
      end

      context "when a saved mainnet connection moves to testnet networks" do
        subject(:connection) do
          create(:x402_connection, :mainnet, :saved_before_switch, organization:).tap { |saved| saved.networks = networks }
        end

        it { expect(connection.errors.messages[:networks]).to eq(["mainnet_not_downgradable"]) }

        context "with the mainnet flag" do
          let(:organization) { create(:organization, feature_flags: ["x402_mainnet"]) }

          it { expect(connection.errors.messages[:networks]).to eq(["environment_not_enabled"]) }
        end
      end

      context "when a saved testnet connection moves to mainnet networks" do
        subject(:connection) do
          create(:x402_connection, :saved_before_switch, organization:).tap { |saved| saved.networks = networks }
        end

        let(:organization) { create(:organization, feature_flags: ["x402_mainnet"]) }
        let(:networks) { ["eip155:8453"] }

        it { expect(connection.errors).to be_empty }
      end

      context "without networks" do
        let(:networks) { nil }

        it { expect(connection.errors.messages[:networks]).to eq(["value_is_mandatory"]) }
      end
    end

    describe "payout_addresses validation" do
      before { connection.valid? }

      context "when an SVM network has only an EVM payout address" do
        let(:networks) { ["eip155:84532", "solana:EtWTRABZaYq6iMfeYKouRu166VU2xqa1"] }

        it { expect(connection.validation_error_messages[:payout_addresses]).to eq(svm: ["value_is_mandatory"]) }
      end

      context "when an EVM network has only an SVM payout address" do
        let(:payout_addresses) { {"svm" => svm_address} }

        it { expect(connection.validation_error_messages[:payout_addresses]).to eq(evm: ["value_is_mandatory"]) }
      end

      context "with a mixed-case EVM address whose checksum is wrong" do
        let(:evm_address) { "0x5AAeb6053F3E94C9b9A09f33669435E7Ef1BeAed" }

        it { expect(connection.validation_error_messages[:payout_addresses]).to eq(evm: ["invalid_checksum"]) }
      end

      context "with a lowercase EVM address" do
        let(:evm_address) { "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed" }

        it "stores the checksummed address" do
          expect(connection.errors).to be_empty
          expect(connection.payout_addresses).to eq("evm" => "0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed")
        end
      end

      context "with an uppercase EVM address" do
        let(:evm_address) { "0x5AAEB6053F3E94C9B9A09F33669435E7EF1BEAED" }

        it { expect(connection.payout_addresses).to eq("evm" => "0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed") }
      end

      context "with a truncated EVM address" do
        let(:evm_address) { "0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeA" }

        it { expect(connection.validation_error_messages[:payout_addresses]).to eq(evm: ["invalid_format"]) }
      end

      context "with a transaction signature as the SVM address" do
        let(:networks) { ["solana:EtWTRABZaYq6iMfeYKouRu166VU2xqa1"] }
        let(:payout_addresses) { {"svm" => X402::Base58.encode("\x01".b * 64)} }

        it { expect(connection.validation_error_messages[:payout_addresses]).to eq(svm: ["invalid_format"]) }
      end

      context "with malformed addresses for both families" do
        let(:networks) { ["eip155:84532", "solana:EtWTRABZaYq6iMfeYKouRu166VU2xqa1"] }
        let(:payout_addresses) { {"evm" => "0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeA", "svm" => X402::Base58.encode("\x01".b * 64)} }

        it { expect(connection.validation_error_messages[:payout_addresses]).to eq(evm: ["invalid_format"], svm: ["invalid_format"]) }
      end

      context "with an unknown family" do
        let(:payout_addresses) { {"evm" => evm_address, "sui" => evm_address} }

        it { expect(connection.validation_error_messages[:payout_addresses]).to eq(["value_is_invalid"]) }
      end

      context "with payout addresses that are not an object" do
        let(:payout_addresses) { [evm_address] }

        it { expect(connection.validation_error_messages[:payout_addresses]).to eq(["value_is_invalid"]) }
      end

      context "without payout addresses" do
        let(:payout_addresses) { nil }

        it { expect(connection.validation_error_messages[:payout_addresses]).to eq(["value_is_invalid"]) }
      end

      context "with symbol keys" do
        let(:payout_addresses) { {evm: evm_address.downcase} }

        it "stores the normalised address" do
          expect(connection.errors).to be_empty
          expect(connection.payout_addresses).to eq("evm" => evm_address)
        end
      end

      context "with an address for a family no network uses" do
        let(:payout_addresses) { {"evm" => evm_address, "svm" => svm_address} }

        it { expect(connection.errors).to be_empty }
      end
    end

    describe "auto_create_customers validation" do
      subject(:connection) { build(:x402_connection, auto_create_customers: nil) }

      before { connection.valid? }

      it { expect(connection.errors.messages[:auto_create_customers]).to eq(["value_is_invalid"]) }
    end

    describe "allowed_origins validation" do
      subject(:connection) { build(:x402_connection, allowed_origins:) }

      let(:allowed_origins) { ["https://api.example.com"] }
      let(:errors) { connection.errors.to_hash[:allowed_origins] }

      before { connection.valid? }

      context "with an empty list" do
        let(:allowed_origins) { [] }

        it { expect(errors).to eq(["value_is_mandatory"]) }
      end

      context "with nil" do
        let(:allowed_origins) { nil }

        it { expect(errors).to eq(["value_is_mandatory"]) }
      end

      context "with a non-canonical origin duplicating a canonical one" do
        let(:allowed_origins) { ["HTTPS://API.example.com:443/", "https://api.example.com"] }

        it "stores the canonical origin once" do
          expect(connection.errors).to be_empty
          expect(connection.allowed_origins).to eq(["https://api.example.com"])
        end
      end

      context "with a non-default port" do
        let(:allowed_origins) { ["https://api.example.com:8443"] }

        it "keeps the port" do
          expect(connection.errors).to be_empty
          expect(connection.allowed_origins).to eq(["https://api.example.com:8443"])
        end
      end

      context "with loopback origins over http" do
        let(:allowed_origins) { ["http://localhost:3000", "http://127.0.0.1:3000", "http://[::1]:3000"] }

        it { expect(connection.errors).to be_empty }
      end

      context "with http on a public host" do
        let(:allowed_origins) { ["http://api.example.com"] }

        it { expect(errors).to eq(["invalid_format"]) }
      end

      context "with a path" do
        let(:allowed_origins) { ["https://api.example.com/v1"] }

        it { expect(errors).to eq(["invalid_format"]) }
      end

      context "with credentials" do
        let(:allowed_origins) { ["https://user@api.example.com"] }

        it { expect(errors).to eq(["invalid_format"]) }
      end

      context "with another scheme" do
        let(:allowed_origins) { ["ftp://api.example.com"] }

        it { expect(errors).to eq(["invalid_format"]) }
      end

      context "without a scheme" do
        let(:allowed_origins) { ["api.example.com"] }

        it { expect(errors).to eq(["invalid_format"]) }
      end

      context "with a nil entry beside a valid origin" do
        let(:allowed_origins) { ["https://api.example.com", nil] }

        it { expect(errors).to eq(["invalid_format"]) }
      end

      context "with several invalid origins" do
        let(:allowed_origins) { ["api.example.com", "ftp://api.example.com"] }

        it { expect(errors).to eq(["invalid_format"]) }
      end

      context "with more than ten origins" do
        let(:allowed_origins) { Array.new(11) { |n| "https://a#{n}.example.com" } }

        it { expect(errors).to eq(["value_is_too_long"]) }
      end

      context "with more than ten entries that de-duplicate to ten" do
        let(:allowed_origins) { Array.new(10) { |n| "https://a#{n}.example.com" } + ["HTTPS://A0.example.com"] }

        it "is valid" do
          expect(connection.errors).to be_empty
          expect(connection.allowed_origins.size).to eq(10)
        end
      end
    end
  end

  describe "#validation_error_messages" do
    before { connection.valid? }

    context "with errors on other attributes" do
      let(:networks) { ["eip155:84532", "solana:5eykt4UsFv8P8NJdTREpY1vzqKqZKvdp"] }

      it "keeps them flat beside the payout addresses grouped by family" do
        expect(connection.validation_error_messages).to eq(networks: ["mixed_environments"], payout_addresses: {svm: ["value_is_mandatory"]})
      end
    end

    context "without payout address errors" do
      let(:networks) { ["eip155:8453", "eip155:84532"] }

      it { expect(connection.validation_error_messages).to eq(networks: ["mixed_environments"]) }
    end
  end

  describe "#environment_enabled?" do
    it { expect(connection.environment_enabled?).to be(true) }

    context "with mainnet networks" do
      let(:networks) { ["eip155:8453"] }

      it { expect(connection.environment_enabled?).to be(false) }
    end

    context "with the mainnet flag" do
      let(:organization) { create(:organization, feature_flags: ["x402_mainnet"]) }

      it { expect(connection.environment_enabled?).to be(false) }

      context "with mainnet networks" do
        let(:networks) { ["eip155:8453"] }

        it { expect(connection.environment_enabled?).to be(true) }
      end
    end

    context "with a sandbox holding the mainnet flag" do
      let(:organization) { create(:organization, :sandbox, feature_flags: ["x402_mainnet"]) }

      it { expect(connection.environment_enabled?).to be(true) }

      context "with mainnet networks" do
        let(:networks) { ["eip155:8453"] }

        it { expect(connection.environment_enabled?).to be(false) }
      end
    end
  end

  describe "#mainnet?" do
    it { expect(connection.mainnet?).to be(false) }

    context "with mainnet networks" do
      let(:networks) { ["eip155:8453"] }

      it { expect(connection.mainnet?).to be(true) }
    end
  end

  describe "secrets" do
    let(:connection) { create(:x402_connection, cdp_api_key_id: "key-id", cdp_api_key_secret: "key-secret") }

    it "keeps the CDP key encrypted at rest" do
      expect(connection.reload.cdp_api_key_secret).to eq("key-secret")
      expect(connection.ciphertext_for(:secrets)).not_to include("key-secret")
    end
  end

  describe "unique code index" do
    subject(:insert) { duplicate.save(validate: false) }

    let(:organization) { create(:organization) }
    let(:duplicate) { build(:x402_connection, organization:, code: "cdp") }

    context "when a kept connection holds the code" do
      before { create(:x402_connection, organization:, code: "cdp") }

      it { expect { insert }.to raise_error(ActiveRecord::RecordNotUnique, /index_x402_connections_on_organization_id_and_code/) }
    end

    context "when a discarded connection holds the code" do
      before { create(:x402_connection, :discarded, organization:, code: "cdp") }

      it { expect(insert).to be(true) }
    end
  end
end
