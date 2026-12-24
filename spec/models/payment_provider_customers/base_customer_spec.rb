# frozen_string_literal: true

RSpec.describe PaymentProviderCustomers::BaseCustomer do
  subject(:integration_customer) { described_class.new(attributes) }

  let(:attributes) { {} }

  it { is_expected.to belong_to(:organization) }

  it { expect(described_class).to be_soft_deletable }

  it "uses the payment_provider_customers table" do
    expect(described_class.table_name).to eq("payment_provider_customers")
  end

  describe "validations" do
    subject { create(:stripe_customer, code: "stripe_eu") }

    it { is_expected.to validate_uniqueness_of(:code).scoped_to(:customer_id).allow_nil }

    describe "customer_id uniqueness" do
      let(:existing) { create(:stripe_customer) }
      let(:connection) { build(connection_factory, customer: existing.customer, organization: existing.organization) }
      let(:connection_factory) { :stripe_customer }

      before { connection.valid? }

      it "rejects a second connection of the same type for the customer" do
        expect(connection.errors.where(:customer_id, :taken)).to be_present
      end

      context "with a connection of another type" do
        let(:connection_factory) { :gocardless_customer }

        it "does not add an error" do
          expect(connection.errors.where(:customer_id, :taken)).not_to be_present
        end
      end

      context "when the existing connection is discarded" do
        let(:existing) { create(:stripe_customer, code: "stripe_eu", deleted_at: Time.current) }
        let(:connection) { build(:stripe_customer, customer: existing.customer, organization: existing.organization, code: "stripe_eu") }

        it "ignores it for the customer and the code" do
          expect(connection.errors.where(:customer_id, :taken)).not_to be_present
          expect(connection.errors.where(:code, :taken)).not_to be_present
        end
      end
    end

    describe "validate_code_is_not_reserved" do
      it "rejects a provider-backed connection using the reserved manual code" do
        customer = create(:customer)
        provider = create(:stripe_provider, organization: customer.organization)
        connection = create(:stripe_customer, customer:, organization: customer.organization, payment_provider: provider)
        connection.code = "lago_manual"

        expect(connection).not_to be_valid
        expect(connection.errors[:code]).to include("value_is_reserved")
      end

      it "allows a null-provider row to use the manual code" do
        customer = create(:customer)
        manual = described_class.new(
          customer:,
          organization: customer.organization,
          type: "PaymentProviderCustomers::BaseCustomer",
          code: "lago_manual"
        )

        expect(manual).to be_valid
      end
    end
  end

  describe "code default" do
    let(:payment_provider) { create(:stripe_provider) }
    let(:connection) do
      build(
        :stripe_customer,
        customer: create(:customer, organization: payment_provider.organization),
        organization: payment_provider.organization,
        payment_provider:,
        code:
      )
    end
    let(:code) { nil }

    before { connection.valid? }

    it "takes the payment provider code before validation" do
      expect(connection.code).to eq(payment_provider.code)
    end

    context "when a code is given" do
      let(:code) { "custom_code" }

      it "keeps the given code" do
        expect(connection.code).to eq("custom_code")
      end
    end
  end

  describe "scopes" do
    describe ".by_code" do
      it "returns connections matching the code" do
        organization = create(:organization)
        matching = create(:stripe_customer, customer: create(:customer, organization:), code: "stripe_eu")
        create(:stripe_customer, customer: create(:customer, organization:), code: "other")

        expect(described_class.by_code("stripe_eu")).to eq([matching])
      end
    end
  end

  describe ".find_connection" do
    subject(:connection) { PaymentProviderCustomers::StripeCustomer.find_connection(customer:, payment_provider_id: provider.id) }

    let(:organization) { create(:organization) }
    let(:customer) { create(:customer, organization:) }
    let(:provider) { create(:stripe_provider, organization:) }
    let(:other_provider) { create(:stripe_provider, organization:) }
    let(:other_connection) { create(:stripe_customer, customer:, payment_provider: other_provider) }

    before do
      other_connection
      create(:gocardless_customer, customer:)
    end

    it "returns the customer's connection of the same type, whatever its provider" do
      expect(connection).to eq(other_connection)
    end

    context "with multi_connection" do
      let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }

      it "does not return a connection to another provider" do
        expect(connection).to be_nil
      end

      context "when the customer has a connection to the provider" do
        let(:other_connection) { create(:stripe_customer, customer:, payment_provider: provider) }

        it "returns it" do
          expect(connection).to eq(other_connection)
        end
      end
    end
  end

  describe "#manual?" do
    it "is true for a null-provider row coded manual" do
      expect(described_class.new(payment_provider_id: nil, code: "lago_manual").manual?).to be(true)
    end

    it "is false for a provider-backed connection coded manual" do
      expect(described_class.new(payment_provider_id: SecureRandom.uuid, code: "lago_manual").manual?).to be(false)
    end

    it "is false for a null-provider row with a different code" do
      expect(described_class.new(payment_provider_id: nil, code: "other").manual?).to be(false)
    end
  end

  describe "#provider_mandate_id" do
    it "assigns and retrieves a setting" do
      integration_customer.provider_mandate_id = "mandate_123"

      expect(integration_customer.provider_mandate_id).to eq("mandate_123")
      expect(integration_customer.settings).to eq("provider_mandate_id" => "mandate_123")
    end
  end

  describe "#sync_with_provider" do
    it "assigns and retrieves a setting" do
      integration_customer.sync_with_provider = true

      expect(integration_customer.sync_with_provider).to be(true)
      expect(integration_customer.settings).to eq("sync_with_provider" => true)
    end
  end

  describe "#legacy_provider_method_id" do
    subject { customer.legacy_provider_method_id }

    context "when payment_method_id is set in settings" do
      let(:customer) { build(:stripe_customer, settings: {"payment_method_id" => "pm_123"}) }

      it { is_expected.to eq("pm_123") }
    end

    context "when only provider_mandate_id is set in settings" do
      let(:customer) { build(:gocardless_customer, settings: {"provider_mandate_id" => "mandate_123"}) }

      it { is_expected.to eq("mandate_123") }
    end

    context "when neither is set" do
      let(:customer) { build(:stripe_customer, settings: {}) }

      it { is_expected.to be_nil }
    end
  end
end
