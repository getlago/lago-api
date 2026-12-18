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

  # The events processor picks the wallet of an event with its own SQL, which repeats the rules that billing and the
  # ongoing balance apply in Ruby. These examples run a copy of that SQL next to them.
  describe "events processor query" do
    let_it_be(:organization) { create(:organization) }
    let_it_be(:customer, refind: true) { create(:customer, organization:) }
    let_it_be(:plan, refind: true) { create(:plan, organization:, amount_currency: "EUR") }
    let_it_be(:subscription) { create(:subscription, customer:, organization:, plan:) }
    let_it_be(:metric) { create(:billable_metric, organization:) }
    let_it_be(:other_metric) { create(:billable_metric, organization:) }

    let(:go_query) do
      <<~SQL.squish
        SELECT wallets.code
        FROM wallets
        WHERE wallets.customer_id = ?
          AND wallets.balance_currency = (SELECT plans.amount_currency FROM plans WHERE plans.id = ?)
          AND wallets.status = 0
          AND wallets.code <> ''
          AND (wallets.expiration_at IS NULL OR wallets.expiration_at > ?)
          AND wallets.balance_cents > 0
          AND wallets.ongoing_balance_cents > 0
          AND (
            'charge' = ANY(wallets.allowed_fee_types)
            OR EXISTS (SELECT 1 FROM wallet_targets WHERE wallet_targets.wallet_id = wallets.id AND wallet_targets.billable_metric_id = ?)
            OR (
              cardinality(wallets.allowed_fee_types) = 0
              AND NOT EXISTS (SELECT 1 FROM wallet_targets WHERE wallet_targets.wallet_id = wallets.id)
            )
          )
        ORDER BY wallets.priority, wallets.expiration_at ASC NULLS LAST, wallets.created_at
        LIMIT 1
      SQL
    end
    let(:out_of_sync) do
      "The wallet rule changed. Make the same change in topWalletCodeQuery (events-processor/models/wallets.go in " \
        "getlago/lago), then copy the new query here."
    end
    let(:charge) { create(:standard_charge, organization:, plan:, billable_metric: metric) }
    let(:invoice) { create(:invoice, customer:, organization:, currency: "EUR", taxes_amount_cents: 0, total_amount_cents: 100) }
    let(:fee) do
      create(:charge_fee, invoice:, subscription:, organization:, charge:,
        amount_cents: 100, precise_amount_cents: 100, taxes_amount_cents: 0, taxes_precise_amount_cents: 0)
    end

    def create_wallet(code, metrics: [], **attributes)
      wallet = create(:wallet, customer:, organization:, code:, balance_cents: 1000, ongoing_balance_cents: 1000, **attributes)
      metrics.each { |billable_metric| create(:wallet_target, wallet:, billable_metric:) }
      wallet
    end

    def picked_by_events_processor(plan_id: subscription.plan_id)
      sql = described_class.sanitize_sql_array([go_query, customer.id, plan_id, Time.current, metric.id])
      described_class.connection.select_value(sql)
    end

    def picked_by_billing
      Credits::AllocatePrepaidCreditsByWalletsService.call!(invoice:).wallet_transactions.keys.first&.code
    end

    def picked_by_ongoing_balance
      allocations = Wallets::Balance::AllocateOngoingUsageByWalletsService.call!(
        customer:,
        wallets: customer.wallets.active.in_application_order.includes(:wallet_targets, :recurring_transaction_rules)
          .reject(&:reserved_for_expiration_invoice?),
        current_usage_fees: [fee],
        draft_invoices_fees: [],
        progressive_billing_fees: [],
        pay_in_advance_fees: []
      ).wallet_allocations

      allocations.find { |_wallet, amount| amount.positive? }&.first&.code
    end

    def expect_same_wallet(code)
      expect(picked_by_billing).to eq(code), "Billing uses #{picked_by_billing.inspect} instead of #{code.inspect}. #{out_of_sync}"
      expect(picked_by_ongoing_balance).to eq(code),
        "The ongoing balance uses #{picked_by_ongoing_balance.inspect} instead of #{code.inspect}. #{out_of_sync}"
    end

    context "with wallets of every order and limit" do
      before do
        fee
        # Created from the last to the first, so the creation order alone gives another result.
        create_wallet("newer", priority: 7, created_at: 1.day.ago)
        create_wallet("older", priority: 7, created_at: 2.days.ago)
        create_wallet("expires_later", priority: 7, expiration_at: 2.days.from_now)
        create_wallet("expires_first", priority: 7, expiration_at: 1.day.from_now)
        create_wallet("charges_and_other_metric", priority: 6, allowed_fee_types: %w[charge], metrics: [other_metric])
        create_wallet("charges", priority: 5, allowed_fee_types: %w[subscription charge])
        create_wallet("subscriptions_and_metric", priority: 4, allowed_fee_types: %w[subscription], metrics: [metric])
        create_wallet("metric", priority: 3, metrics: [other_metric, metric])
        create_wallet("subscriptions", priority: 2, allowed_fee_types: %w[subscription])
        create_wallet("other_metric", priority: 1, metrics: [other_metric])
      end

      it "is the wallet that billing and the ongoing balance use first, until none can pay" do
        picked = Array.new(9) do
          picked_by_events_processor.tap do |code|
            expect_same_wallet(code)
            customer.wallets.find_by(code:)&.update!(status: :terminated)
          end
        end

        expect(picked).to eq([
          "metric", "subscriptions_and_metric", "charges", "charges_and_other_metric",
          "expires_first", "expires_later", "older", "newer", nil
        ])
      end
    end

    context "when the first wallet has no balance left" do
      before do
        fee
        create_wallet("empty", priority: 1, balance_cents: 0)
        create_wallet("one_cent", priority: 2, balance_cents: 1)
      end

      it "is the next wallet, even with one cent" do
        expect(picked_by_events_processor).to eq("one_cent")
        expect_same_wallet("one_cent")
      end
    end

    context "when the first wallet has no code" do
      let(:wallet_without_code) { create_wallet(nil, priority: 1) }

      before do
        fee
        wallet_without_code
        create_wallet("next", priority: 2)
      end

      it "is the next wallet, while billing uses the one without a code" do
        expect(picked_by_events_processor).to eq("next")
        expect(Credits::AllocatePrepaidCreditsByWalletsService.call!(invoice:).wallet_transactions.keys.first)
          .to eq(wallet_without_code), out_of_sync
      end
    end

    context "when the first wallet belongs to another customer" do
      before do
        create(:wallet, customer: create(:customer, organization:), organization:, code: "other_customer",
          priority: 1, balance_cents: 1000, ongoing_balance_cents: 1000)
        create_wallet("own", priority: 2)
      end

      it "is the wallet of the customer" do
        expect(picked_by_events_processor).to eq("own")
      end
    end

    context "when the first wallet is in another currency than the plan" do
      let(:usd_plan) { create(:plan, organization:, amount_currency: "USD") }

      before do
        fee
        create_wallet("usd", priority: 1, currency: "USD")
        create_wallet("eur", priority: 2)
      end

      it "is the wallet in the currency of the plan" do
        expect(picked_by_events_processor).to eq("eur")
        expect(picked_by_events_processor(plan_id: usd_plan.id)).to eq("usd")
        expect_same_wallet("eur")
      end
    end

    context "when the usage of the period already takes the whole first wallet" do
      before do
        create_wallet("used_up", priority: 1, ongoing_balance_cents: 0)
        create_wallet("overdrawn", priority: 2, ongoing_balance_cents: -500)
        create_wallet("next", priority: 3, ongoing_balance_cents: 1)
      end

      it "is the next wallet" do
        expect(picked_by_events_processor).to eq("next")
      end
    end

    context "when the first wallet has expired but is still active" do
      let(:expired_wallet) { create_wallet("expired", priority: 1, expiration_at: Time.current) }

      before do
        freeze_time
        fee
        expired_wallet
        create_wallet("next", priority: 2)
      end

      it "is the next wallet, while billing still uses the expired one" do
        expect(picked_by_events_processor).to eq("next")
        expect_same_wallet("expired")
      end

      context "when it is reserved for its expiration invoice" do
        before { create(:applied_wallet_expiration, wallet: expired_wallet) }

        it "is the next wallet, like billing and the ongoing balance" do
          expect(picked_by_events_processor).to eq("next")
          expect_same_wallet("next")
        end
      end
    end

    it "knows every column of the wallet targets" do
      expect(WalletTarget.column_names).to match_array(%w[id organization_id wallet_id billable_metric_id created_at updated_at]), out_of_sync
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
