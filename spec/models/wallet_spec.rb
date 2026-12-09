# frozen_string_literal: true

require "rails_helper"

RSpec.describe Wallet do
  subject(:wallet) { build(:wallet) }

  it_behaves_like "paper_trail traceable"
  it_behaves_like "a model with a purchase order number"

  it_behaves_like "a connection-resolvable billing object" do
    let(:resolvable) { create(:wallet) }
  end

  describe "enums" do
    it { is_expected.to define_enum_for(:status).with_values(%i[active terminated]) }
  end

  describe "associations" do
    it do
      expect(subject).to belong_to(:organization)
      expect(subject).to belong_to(:customer)
      expect(subject).to belong_to(:billing_entity).optional
      expect(subject).to have_many(:applied_invoice_custom_sections).class_name("Wallet::AppliedInvoiceCustomSection").dependent(:destroy)
      expect(subject).to have_many(:selected_invoice_custom_sections).through(:applied_invoice_custom_sections).source(:invoice_custom_section)
      expect(subject).to have_many(:billing_object_connections).dependent(:destroy)
      expect(subject).to have_one(:metadata).class_name("Metadata::ItemMetadata").dependent(:destroy)
      expect(subject).to have_many(:alerts).class_name("UsageMonitoring::Alert")
      expect(subject).to have_many(:triggered_alerts).class_name("UsageMonitoring::TriggeredAlert")
        .conditions(kind: "triggered")
    end
  end

  describe "Clickhouse associations", clickhouse: true do
    it { is_expected.to have_many(:activity_logs).class_name("Clickhouse::ActivityLog") }
  end

  describe "#billing_entity" do
    let_it_be(:organization) { create_default(:organization) }
    let_it_be(:customer) { create_default(:customer, organization:) }

    context "when wallet has a billing_entity" do
      let(:billing_entity) { create(:billing_entity, organization:) }
      let(:wallet) { create(:wallet, customer:, billing_entity:) }

      it "returns the wallet billing_entity" do
        expect(wallet.billing_entity).to eq(billing_entity)
      end
    end

    context "when wallet does not have a billing_entity" do
      let(:wallet) { create(:wallet, customer:, billing_entity: nil) }

      it "falls back to the customer billing_entity" do
        expect(wallet.billing_entity).to eq(customer.billing_entity)
      end
    end
  end

  describe ".expired" do
    subject { described_class.expired }

    let(:expired_wallet) { create(:wallet, expiration_at: 1.day.ago) }

    before do
      freeze_time
      expired_wallet
      create(:wallet, expiration_at: 1.day.from_now)
      create(:wallet, expiration_at: nil)
    end

    it "returns the wallets whose expiration date is past" do
      expect(subject).to eq([expired_wallet])
    end
  end

  describe ".ready_to_be_refreshed" do
    subject { described_class.ready_to_be_refreshed }

    let(:ready_wallet) { create(:wallet, ready_to_be_refreshed: true) }

    before do
      ready_wallet
      create(:wallet, ready_to_be_refreshed: false)
    end

    it "returns the wallets flagged for a refresh" do
      expect(subject).to eq([ready_wallet])
    end
  end

  describe ".with_positive_balance" do
    subject { described_class.with_positive_balance }

    let(:scoped) { create(:wallet, balance_cents: rand(1..1000)) }

    before do
      create(:wallet, balance_cents: 0)
      create(:wallet, balance_cents: -rand(1..1000), traceable: false)
    end

    it "returns wallets with positive balance cents" do
      expect(subject).to contain_exactly(scoped)
    end
  end

  describe ".in_application_order" do
    subject { described_class.in_application_order }

    let!(:wallet_10_newer) { create(:wallet, priority: 10, created_at: 1.day.ago) }
    let!(:wallet_5) { create(:wallet, priority: 5, created_at: 1.second.ago) }
    let!(:wallet_10_older) { create(:wallet, priority: 10, created_at: 3.days.ago) }
    let!(:wallet_10_expiring_later) { create(:wallet, priority: 10, created_at: 1.second.ago, expiration_at: 2.months.from_now) }
    let!(:wallet_10_expiring_sooner) { create(:wallet, priority: 10, created_at: 2.seconds.ago, expiration_at: 1.month.from_now) }
    let!(:wallet_50) { create(:wallet, created_at: 2.seconds.ago) }

    it "orders by priority, then by expiration_at with non-expiring wallets last, then by created_at" do
      expect(subject.to_a).to eq([
        wallet_5,
        wallet_10_expiring_sooner,
        wallet_10_expiring_later,
        wallet_10_older,
        wallet_10_newer,
        wallet_50
      ])
    end
  end

  describe "validations" do
    it { is_expected.to validate_numericality_of(:rate_amount).is_greater_than(0) }
    it { is_expected.to validate_inclusion_of(:currency).in_array(described_class.currency_list) }
    it { is_expected.to validate_exclusion_of(:invoice_requires_successful_payment).in_array([nil]) }
    it { is_expected.to validate_exclusion_of(:invoice_usage_on_expiration).in_array([nil]) }
    it { is_expected.to validate_numericality_of(:paid_top_up_min_amount_cents).is_greater_than(0).allow_nil }
    it { is_expected.to validate_numericality_of(:paid_top_up_max_amount_cents).is_greater_than(0).allow_nil }
    it { is_expected.to validate_inclusion_of(:priority).in_range(1..50) }

    it "validates than max is greater than min" do
      subject.paid_top_up_min_amount_cents = 100
      subject.paid_top_up_max_amount_cents = 1

      expect(subject).not_to be_valid
      expect(subject.errors["paid_top_up_max_amount_cents"]).to eq ["must_be_greater_than_or_equal_min"]

      subject.paid_top_up_max_amount_cents = subject.paid_top_up_min_amount_cents
      expect(subject).to be_valid
      expect(subject.errors).to be_empty
    end

    it "validates uniqueness of code per customer" do
      customer = create(:customer)
      existing_wallet = create(:wallet, customer:, code: "unique_code")

      subject.customer = customer
      subject.code = existing_wallet.code

      expect(subject).not_to be_valid
      expect(subject.errors["code"]).to eq ["value_already_exist"]

      # Same code with different customer should be valid
      other_customer = create(:customer, organization: customer.organization)
      subject.customer = other_customer
      expect(subject).to be_valid
      expect(subject.errors).to be_empty
    end

    describe "of balance cents" do
      let(:wallet) { build(:wallet, balance_cents:, traceable:) }
      let(:error) { wallet.errors.where(:balance_cents, :greater_than_or_equal_to) }

      before { wallet.valid? }

      context "when wallet is traceable" do
        let(:traceable) { true }

        context "when balance_cents is negative" do
          let(:balance_cents) { rand(1..1000) * -1 }

          it "adds an error" do
            expect(error).to be_present
          end
        end

        context "when balance_cents is zero" do
          let(:balance_cents) { 0 }

          it "does not add an error" do
            expect(error).not_to be_present
          end
        end

        context "when balance_cents is positive" do
          let(:balance_cents) { rand(1..1000) }

          it "does not add an error" do
            expect(error).not_to be_present
          end
        end
      end

      context "when wallet is not traceable" do
        let(:traceable) { false }

        context "when balance_cents is negative" do
          let(:balance_cents) { rand(1..1000) * -1 }

          it "does not add an error" do
            expect(error).not_to be_present
          end
        end

        context "when balance_cents is zero" do
          let(:balance_cents) { 0 }

          it "does not add an error" do
            expect(error).not_to be_present
          end
        end

        context "when balance_cents is positive" do
          let(:balance_cents) { rand(1..1000) }

          it "does not add an error" do
            expect(error).not_to be_present
          end
        end
      end
    end
  end

  describe "currency=" do
    it "assigns the currency to all amounts" do
      wallet.currency = "CAD"

      expect(wallet).to have_attributes(
        balance_currency: "CAD",
        consumed_amount_currency: "CAD"
      )
    end
  end

  describe "money attributes" do
    subject(:wallet) do
      build(
        :wallet,
        currency: "USD",
        balance_cents: 1_000,
        consumed_amount_cents: 200,
        ongoing_balance_cents: 800,
        ongoing_usage_balance_cents: 300
      )
    end

    it "returns the amounts in the wallet currency" do
      expect(wallet).to have_attributes(
        balance: Money.new(1_000, "USD"),
        consumed_amount: Money.new(200, "USD"),
        ongoing_balance: Money.new(800, "USD"),
        ongoing_usage_balance: Money.new(300, "USD")
      )
    end
  end

  describe "currency" do
    it "returns the wallet currency" do
      expect(wallet.currency).to eq(wallet.balance_currency)
    end
  end

  describe "limited_fee_types?" do
    context "when allowed_fee_types is present" do
      before { wallet.allowed_fee_types = %w[charge] }

      it "returns true" do
        expect(wallet.limited_fee_types?).to be true
      end
    end

    context "when allowed_fee_types is empty" do
      before { wallet.allowed_fee_types = [] }

      it "returns false" do
        expect(wallet.limited_fee_types?).to be false
      end
    end
  end

  describe "limited_to_billable_metrics?" do
    context "when wallet_targets are present" do
      before { create(:wallet_target, wallet:) }

      it "returns true" do
        expect(wallet.limited_to_billable_metrics?).to be true
      end
    end

    context "when wallet targets are not present" do
      it "returns false" do
        expect(wallet.limited_to_billable_metrics?).to be false
      end
    end
  end

  describe "#reserved_for_expiration_invoice?" do
    subject(:wallet) { create(:wallet, expiration_at:) }

    let(:expiration_at) { 1.hour.ago }
    let(:invoice_status) { :failed }

    before do
      invoice = create(:invoice, organization: wallet.organization, customer: wallet.customer, status: invoice_status)
      create(:applied_wallet_expiration, wallet:, invoice:)
    end

    it "is true once the expiration of the expired wallet is invoiced" do
      expect(wallet).to be_reserved_for_expiration_invoice
    end

    context "when its expiration invoice is settled" do
      let(:invoice_status) { :finalized }

      it { expect(wallet).to be_reserved_for_expiration_invoice }
    end

    context "when the wallet is not expired" do
      let(:expiration_at) { 1.hour.from_now }

      it { expect(wallet).not_to be_reserved_for_expiration_invoice }
    end

    context "when the expiration of the wallet is not invoiced" do
      before { AppliedWalletExpiration.where(wallet:).delete_all }

      it { expect(wallet).not_to be_reserved_for_expiration_invoice }
    end
  end

  describe "#expiration_invoicing_enabled?", :premium do
    subject(:wallet) { build(:wallet, organization:, invoice_usage_on_expiration:) }

    let(:organization) { build(:organization, feature_flags:) }
    let(:feature_flags) { ["invoice_usage_on_wallet_expiration"] }
    let(:invoice_usage_on_expiration) { true }

    it { expect(wallet.expiration_invoicing_enabled?).to be(true) }

    context "when the wallet does not invoice its usage on expiration" do
      let(:invoice_usage_on_expiration) { false }

      it { expect(wallet.expiration_invoicing_enabled?).to be(false) }
    end

    context "when the feature flag is disabled" do
      let(:feature_flags) { [] }

      it { expect(wallet.expiration_invoicing_enabled?).to be(false) }
    end

    context "without a premium license", premium: false do
      it { expect(wallet.expiration_invoicing_enabled?).to be(false) }
    end
  end

  describe "#paid_top_up_min_credits" do
    it "converts min amount cents to credits using the wallet rate" do
      wallet.rate_amount = 25
      wallet.paid_top_up_min_amount_cents = 1_00
      expect(wallet.paid_top_up_min_credits).to eq(0.04)

      wallet.paid_top_up_min_amount_cents = nil
      expect(wallet.paid_top_up_min_credits).to be_nil
    end
  end

  describe "#paid_top_up_max_credits" do
    it "converts max amount cents to credits using the wallet rate" do
      wallet.paid_top_up_max_amount_cents = 5_00
      expect(wallet.paid_top_up_max_credits).to eq(5.0)

      wallet.paid_top_up_max_amount_cents = nil
      expect(wallet.paid_top_up_max_credits).to be_nil
    end
  end

  describe "LIMITATION_FEE_TYPES" do
    it "lists every fee type but credit purchases and add-ons, as strings" do
      expect(described_class::LIMITATION_FEE_TYPES).to eq((Fee::FEE_TYPES - %i[credit_purchase add_on]).map(&:to_s))
      expect(described_class::LIMITATION_FEE_TYPES).not_to include("credit_purchase")
      expect(described_class::LIMITATION_FEE_TYPES).not_to include("add_on")
      expect(described_class::LIMITATION_FEE_TYPES).to include("charge", "subscription")
    end
  end

  describe "REFRESH_RELEVANT_ATTRIBUTES" do
    # If this list changes, you MUST decide whether the new/removed column
    # should trigger Customers::RefreshWalletsService and update
    # Wallet::REFRESH_RELEVANT_ATTRIBUTES accordingly.
    non_refresh_relevant_attributes = %w[
      id
      balance_cents
      balance_currency
      consumed_amount_cents
      consumed_amount_currency
      consumed_credits
      credits_balance
      credits_ongoing_balance
      credits_ongoing_usage_balance
      depleted_ongoing_balance
      expiration_at
      invoice_requires_successful_payment
      invoice_usage_on_expiration
      last_balance_sync_at
      last_consumed_credit_at
      last_ongoing_balance_sync_at
      lock_version
      name
      ongoing_balance_cents
      ongoing_billable_metric_amounts
      ongoing_usage_balance_cents
      paid_top_up_max_amount_cents
      paid_top_up_min_amount_cents
      payment_method_type
      payment_term
      rate_amount
      ready_to_be_refreshed
      skip_invoice_custom_sections
      status
      terminated_at
      traceable
      x402_enabled
      created_at
      updated_at
      billing_entity_id
      customer_id
      organization_id
      payment_method_id
      purchase_order_number
    ].freeze

    it "covers every column that does not need to trigger a refresh" do
      expect(described_class.column_names - described_class::REFRESH_RELEVANT_ATTRIBUTES)
        .to match_array(non_refresh_relevant_attributes)
    end
  end
end
