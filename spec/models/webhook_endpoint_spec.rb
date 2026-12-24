# frozen_string_literal: true

require "rails_helper"

RSpec.describe WebhookEndpoint do
  it { is_expected.to define_enum_for(:signature_algo).with_values(jwt: 0, hmac: 1, standard_webhooks: 2) }

  it { is_expected.to belong_to(:organization) }
  it { is_expected.to have_many(:webhooks).dependent(:delete_all) }
  it { is_expected.to have_many(:signing_keys).class_name("WebhookEndpointSigningKey").dependent(:delete_all) }

  it { is_expected.to validate_presence_of(:webhook_url) }

  describe "Scopes" do
    describe ".listening_to" do
      subject(:endpoints) { organization.webhook_endpoints.listening_to("subscription.termination_alert") }

      let(:organization) { create(:organization, webhook_url: nil) }
      let(:all_types_endpoint) { create(:webhook_endpoint, organization:, event_types: nil) }
      let(:matching_endpoint) do
        create(:webhook_endpoint, organization:, event_types: ["invoice.created", "subscription.termination_alert"])
      end
      let(:other_types_endpoint) { create(:webhook_endpoint, organization:, event_types: ["invoice.created"]) }
      let(:empty_types_endpoint) { create(:webhook_endpoint, organization:, event_types: []) }

      before do
        all_types_endpoint
        matching_endpoint
        other_types_endpoint
        empty_types_endpoint
      end

      it "returns the endpoints with no type filter or with the type" do
        expect(empty_types_endpoint.reload.event_types).to eq([])
        expect(endpoints).to match_array([all_types_endpoint, matching_endpoint])
      end
    end
  end

  describe "validations" do
    subject(:webhook_endpoint) { build(:webhook_endpoint) }

    describe "of webhook url uniqueness" do
      let(:errors) { webhook_endpoint.errors }

      context "when it is unique in scope of organization" do
        it "does not add an error" do
          expect(errors.where(:webhook_url, :taken)).not_to be_present
        end
      end

      context "when it not is unique in scope of organization" do
        subject(:webhook_endpoint) do
          build(:webhook_endpoint, organization:, webhook_url: organization.webhook_endpoints.first.webhook_url)
        end

        let(:organization) { create(:organization) }
        let(:errors) { webhook_endpoint.errors }

        before { webhook_endpoint.valid? }

        it "adds an error" do
          expect(errors.where(:webhook_url, :taken)).to be_present
        end
      end
    end

    context "when http webhook url is valid" do
      before { webhook_endpoint.webhook_url = "http://foo.bar" }

      it "is valid" do
        expect(webhook_endpoint).to be_valid
      end
    end

    context "when https webhook url is valid" do
      before { webhook_endpoint.webhook_url = "https://foo.bar" }

      it "is valid" do
        expect(webhook_endpoint).to be_valid
      end
    end

    context "when webhook url is invalid" do
      before { webhook_endpoint.webhook_url = "foobar" }

      it "is invalid" do
        expect(webhook_endpoint).not_to be_valid
      end
    end

    describe "event_type validity" do
      context "when nil" do
        before { webhook_endpoint.event_types = nil }

        it "is valid" do
          expect(webhook_endpoint).to be_valid
        end
      end

      context "when an empty array" do
        before { webhook_endpoint.event_types = [] }

        it "is valid" do
          expect(webhook_endpoint).to be_valid
        end
      end

      context "when not an array" do
        before { webhook_endpoint.event_types = "not_an_array" }

        it "is not valid" do
          expect(webhook_endpoint).not_to be_valid
        end
      end

      context "when contains valid types" do
        before { webhook_endpoint.event_types = ["customer.updated"] }

        it "is valid" do
          expect(webhook_endpoint).to be_valid
        end
      end

      context "when contains invalid types" do
        before { webhook_endpoint.event_types = ["invalid.event"] }

        it "is not valid" do
          expect(webhook_endpoint).not_to be_valid
        end
      end
    end
  end

  describe ".validation_codes" do
    subject(:codes) { described_class.validation_codes(webhook_endpoint.errors) }

    let(:webhook_endpoint) { build(:webhook_endpoint, webhook_url: "foobar", event_types: ["wrong.type"]) }

    before { webhook_endpoint.valid? }

    it "replaces the sentences with a token and keeps the codes" do
      expect(webhook_endpoint.errors.messages).to eq(
        webhook_url: ["url_is_invalid"],
        event_types: ["contains invalid types: [\"wrong.type\"]"]
      )
      expect(codes).to eq(webhook_url: ["url_is_invalid"], event_types: ["value_is_invalid"])
    end
  end

  describe "V1_SIGNATURE_ALGO_RULE" do
    subject(:rule) { described_class::V1_SIGNATURE_ALGO_RULE }

    it "allows every algorithm, with jwt as the default" do
      expect(rule.allowed_values).to eq(%w[jwt hmac standard_webhooks])
      expect(rule.default).to eq("jwt")
      expect(rule.allow?(:standard_webhooks)).to be(true)
      expect(rule.allow?("foo")).to be(false)
      expect(rule.allow?(nil)).to be(false)
    end
  end

  describe "V2_SIGNATURE_ALGO_RULE" do
    subject(:rule) { described_class::V2_SIGNATURE_ALGO_RULE }

    it "only allows standard_webhooks, its default" do
      expect(rule.allowed_values).to eq(%w[standard_webhooks])
      expect(rule.default).to eq("standard_webhooks")
      expect(rule.allow?(:standard_webhooks)).to be(true)
      expect(rule.allow?("jwt")).to be(false)
      expect(rule.allow?(nil)).to be(false)
    end
  end

  describe "#current_signing_key" do
    subject { webhook_endpoint.current_signing_key }

    let(:webhook_endpoint) { create(:webhook_endpoint, signature_algo: :standard_webhooks) }

    context "when the endpoint has no signing key" do
      it { is_expected.to be_nil }
    end

    context "when the endpoint has several signing keys" do
      let(:latest_key) { create(:webhook_endpoint_signing_key, webhook_endpoint:, created_at: 1.hour.ago) }

      before do
        create(:webhook_endpoint_signing_key, webhook_endpoint:, created_at: 2.hours.ago)
        latest_key
        # A newer key of another endpoint must not be picked.
        create(:webhook_endpoint_signing_key, created_at: Time.current)
      end

      it "returns the most recent key of the endpoint" do
        expect(subject).to eq(latest_key)
      end
    end
  end

  describe "#exposed_signing_keys" do
    subject(:exposed_signing_keys) { webhook_endpoint.exposed_signing_keys }

    let(:webhook_endpoint) { create(:webhook_endpoint, signature_algo: :standard_webhooks) }

    context "when the endpoint has no signing key" do
      it { is_expected.to be_empty }
    end

    context "when the endpoint has several signing keys" do
      let(:older_key) { create(:webhook_endpoint_signing_key, webhook_endpoint:, created_at: 2.hours.ago) }
      let(:newer_key) { create(:webhook_endpoint_signing_key, webhook_endpoint:, created_at: 1.hour.ago) }

      before do
        newer_key
        older_key
        # A key of another endpoint must not be returned.
        create(:webhook_endpoint_signing_key, created_at: 3.hours.ago)
      end

      it "returns the keys of the endpoint oldest first" do
        expect(exposed_signing_keys.to_a).to eq([older_key, newer_key])
      end
    end

    %w[jwt hmac].each do |signature_algo|
      context "when a #{signature_algo} endpoint kept a signing key" do
        let(:webhook_endpoint) { create(:webhook_endpoint, signature_algo:) }

        before { create(:webhook_endpoint_signing_key, webhook_endpoint:) }

        it { is_expected.to be_empty }
      end
    end
  end

  describe "callbacks" do
    describe "#normalize_event_types" do
      subject(:webhook_endpoint) { build(:webhook_endpoint, event_types:) }

      context "when event_types contains duplicates, blanks, mixed case and whitespaces" do
        let(:event_types) {
          [
            " Customer.Created ",
            "invoice.drafted ",
            " Invoice.DRAFTED",
            nil,
            "  ",
            ""
          ]
        }

        it "normalizes the event types" do
          webhook_endpoint.valid?
          expect(webhook_endpoint).to be_valid
          expect(webhook_endpoint.event_types).to eq(["customer.created", "invoice.drafted"])
        end
      end

      context "when event_types contains a renamed event type" do
        let(:event_types) { ["invoice.drafted", "credit_note.provider_refund_failure"] }

        it "replaces it with its current name" do
          webhook_endpoint.valid?
          expect(webhook_endpoint).to be_valid
          expect(webhook_endpoint.event_types).to eq(["invoice.drafted", "credit_note.refund_failure"])
        end
      end

      context "when event_types is nil" do
        let(:event_types) { nil }

        it "does not change event_types" do
          webhook_endpoint.valid?
          expect(webhook_endpoint).to be_valid
          expect(webhook_endpoint.event_types).to be_nil
        end
      end

      context "when event_types contains *" do
        let(:event_types) { ["*"] }

        it "sets event_types to nil" do
          webhook_endpoint.valid?
          expect(webhook_endpoint).to be_valid
          expect(webhook_endpoint.event_types).to be_nil
        end
      end

      context "when event_types contains * and other values" do
        let(:event_types) { ["*", "customer.created"] }

        it "does not change event_types" do
          webhook_endpoint.valid?
          expect(webhook_endpoint).not_to be_valid
          expect(webhook_endpoint.event_types).to eq(["*", "customer.created"])
        end
      end
    end
  end

  describe "constants" do
    describe "WEBHOOK_EVENT_TYPES" do
      it "matches configured event names to registered webhook handlers" do
        event_types = YAML.safe_load_file(Rails.root.join("config/webhook_event_types.yml")).values
        documented_types = event_types.map { |event| event.fetch("name") }
        product_catalog_types = event_types.filter_map do |event|
          event.fetch("name") if event["product_catalog_only"]
        end
        handler_types = SendWebhookJob::WEBHOOK_SERVICES.keys

        expect(handler_types.sort).to eq(documented_types.sort)

        resource_namespaces = {
          "product_category" => Webhooks::ProductCategories,
          "product" => Webhooks::Products,
          "product_filter" => Webhooks::ProductFilters,
          "rate_card" => Webhooks::RateCards,
          "rate_card_rate" => Webhooks::RateCardRates,
          "plan" => Webhooks::Plans,
          "plan_rate_card" => Webhooks::PlanRateCards,
          "plan_entitlement" => Webhooks::PlanEntitlements,
          "contract_rate_card" => Webhooks::ContractRateCards,
          "contract_entitlement" => Webhooks::ContractEntitlements,
          "plan_wallet" => Webhooks::PlanWallets,
          "contract_wallet" => Webhooks::ContractWallets,
          "contract_wallet_transaction" => Webhooks::ContractWalletTransactions,
          "contract" => Webhooks::Contracts
        }

        expected_mappings = product_catalog_types.to_h do |event_type|
          resource, action = event_type.split(".")
          service_class = resource_namespaces.fetch(resource).const_get("#{action.camelize}Service")
          [event_type, service_class]
        end

        expect(SendWebhookJob::WEBHOOK_SERVICES.slice(*product_catalog_types)).to eq(expected_mappings)
      end

      it "matches the webhook_type each handler delivers" do
        delivered_types = SendWebhookJob::WEBHOOK_SERVICES.transform_values do |service|
          service.new(object: nil).send(:webhook_type)
        end

        expect(delivered_types).to eq(SendWebhookJob::WEBHOOK_SERVICES.to_h { |type, _| [type, type] })
      end
    end
  end

  describe "product catalog event type validation" do
    subject(:webhook_endpoint) { build(:webhook_endpoint, event_types:) }

    context "when selecting a documented product catalog event" do
      let(:event_types) { ["product.created"] }

      it "is valid regardless of catalog feature enablement" do
        expect(webhook_endpoint).to be_valid
      end
    end

    context "when selecting an unknown event" do
      let(:event_types) { ["product.unknown"] }

      it "is invalid" do
        expect(webhook_endpoint).not_to be_valid
      end
    end
  end
end
