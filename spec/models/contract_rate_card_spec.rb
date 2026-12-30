# frozen_string_literal: true

require "rails_helper"

RSpec.describe ContractRateCard do
  subject(:contract_rate_card) { build(:contract_rate_card) }

  it_behaves_like "paper_trail traceable"

  context "when the billing clock moves", versioning: true do
    let(:contract_rate_card) { create(:contract_rate_card, billing_timezone: "UTC", next_billing_at: Time.utc(2026, 11, 1)) }

    it "records no version for the clock alone" do
      expect { contract_rate_card.update!(next_billing_at: Time.utc(2026, 12, 1)) }
        .not_to change { contract_rate_card.versions.count }
    end

    it "records an edit made with it, and its snapshot keeps the clock" do
      expect { contract_rate_card.update!(next_billing_at: Time.utc(2026, 12, 1), billing_anchor_date: Date.new(2026, 11, 15)) }
        .to change { contract_rate_card.versions.count }.by(1)

      version = contract_rate_card.versions.last
      expect(version.changeset.keys).to include("billing_anchor_date")
      expect(version.reify(dup: true).next_billing_at).to eq(Time.utc(2026, 11, 1))
    end
  end

  describe "enums" do
    it do
      expect(contract_rate_card).to define_enum_for(:billing_scope)
        .backed_by_column_of_type(:enum)
        .with_values(cycle: "cycle", segment: "segment")
        .with_default(:cycle)
        .with_prefix
        .validating(allowing_nil: false)
    end
  end

  describe "associations" do
    it do
      expect(contract_rate_card).to belong_to(:organization)
      expect(contract_rate_card).to belong_to(:contract)
      expect(contract_rate_card).to belong_to(:rate_card)
      expect(contract_rate_card).to have_many(:terms).order([:effective_date, :created_at, :id]).class_name("ContractRateCardTerm").inverse_of(:contract_rate_card)
      expect(contract_rate_card).to have_many(:rate_phases).order(:position)
      expect(contract_rate_card).to have_one(:earliest_pending_periodic_operation).class_name("BillingOperation")
      expect(contract_rate_card).to have_one(:latest_completed_periodic_operation).class_name("BillingOperation")
      expect(contract_rate_card).to have_many(:billing_operations).inverse_of(:contract_rate_card)
      expect(contract_rate_card).to have_many(:units_changes).class_name("BillingOperation").order(:billing_at)
        .conditions(action_type: "reconcile_advance_coverage", reason: "contract_units_change")
      expect(contract_rate_card).to have_many(:daily_usages)
      expect(contract_rate_card).to have_many(:fees)
      expect(contract_rate_card).to have_one(:product).through(:rate_card)
    end
  end

  describe "Scopes" do
    describe ".priced" do
      let(:organization) { create(:organization) }

      it "takes the cards whose rate card has a rate" do
        priced = create(:contract_rate_card, organization:, rate_card: create(:rate_card_rate, organization:).rate_card)
        create(:contract_rate_card, organization:)

        expect(described_class.priced).to contain_exactly(priced)
      end
    end

    describe ".for_slice" do
      let(:organization) { create(:organization) }
      let(:product) { create(:product, organization:) }
      let(:product_filter) { create(:product_filter, organization:, product:) }
      let(:product_card) { create(:contract_rate_card, organization:, rate_card: create(:rate_card, organization:, product:)) }
      let(:filter_card) do
        create(:contract_rate_card, organization:, rate_card: create(:rate_card, organization:, product:, product_filter:))
      end

      before do
        product_card
        filter_card
        create(:contract_rate_card, organization:)
      end

      it "takes the cards whose rate card prices the product alone" do
        expect(described_class.for_slice(product.id, nil)).to eq([product_card])
      end

      it "takes the cards whose rate card prices the product filter" do
        expect(described_class.for_slice(product.id, product_filter.id)).to eq([filter_card])
      end
    end

    describe ".starting_before_contract_end" do
      let(:organization) { create(:organization) }
      let(:customer) { create(:customer, organization:, timezone: customer_timezone) }
      let(:customer_timezone) { nil }
      let(:contract) { create(:contract, organization:, customer:, started_at: Time.utc(2026, 1, 1), ended_at:, terminated_at:) }
      let(:ended_at) { nil }
      let(:terminated_at) { nil }
      let(:billing_timezone) { nil }
      let(:card) { create(:contract_rate_card, organization:, contract:, billing_timezone:, effective_date: Date.new(2026, 3, 1)) }

      before { card }

      it "takes a card whose contract has no end" do
        expect(described_class.starting_before_contract_end).to eq([card])
      end

      context "when the contract is terminated on the card's first day" do
        let(:terminated_at) { Time.utc(2026, 3, 1, 14) }

        it "takes the card" do
          expect(described_class.starting_before_contract_end).to eq([card])
        end
      end

      context "when the contract is terminated before the card starts" do
        let(:terminated_at) { Time.utc(2026, 2, 15) }

        it "leaves out the card" do
          expect(described_class.starting_before_contract_end).to be_empty
        end
      end

      # A contract kept running past its planned end still stopped serving at that end.
      context "when the planned end came before the termination" do
        let(:ended_at) { Time.utc(2026, 2, 15) }
        let(:terminated_at) { Time.utc(2026, 4, 1) }

        it "leaves out the card" do
          expect(described_class.starting_before_contract_end).to be_empty
        end
      end

      # The card starts at midnight where it was created, not where the customer is now.
      context "when the card stores a timezone east of the customer's" do
        let(:billing_timezone) { "Asia/Tokyo" }
        let(:terminated_at) { Time.utc(2026, 2, 28, 20) } # after Mar 1 00:00 in Tokyo (Feb 28 15:00Z)

        it "takes the card that started in its own timezone before the termination" do
          expect(described_class.starting_before_contract_end).to eq([card])
        end
      end

      context "when the card stores a timezone west of the customer's" do
        let(:billing_timezone) { "America/New_York" }
        let(:terminated_at) { Time.utc(2026, 3, 1, 2) } # before Mar 1 00:00 in New York (05:00Z)

        it "leaves out the card that starts after the termination in its own timezone" do
          expect(described_class.starting_before_contract_end).to be_empty
        end
      end

      context "when the card has no stored timezone" do
        let(:customer_timezone) { "Asia/Tokyo" }
        let(:terminated_at) { Time.utc(2026, 2, 28, 20) }

        it "reads the start in the customer's timezone" do
          expect(described_class.starting_before_contract_end).to eq([card])
        end

        context "when the customer is in UTC" do
          let(:customer_timezone) { "UTC" }

          it "leaves out the card" do
            expect(described_class.starting_before_contract_end).to be_empty
          end
        end
      end
    end

    describe ".due_for_billing" do
      let(:organization) { create(:organization) }
      let(:customer) { create(:customer, organization:, timezone: "UTC") }
      let(:timestamp) { Time.utc(2026, 11, 15, 0, 17) }
      let(:started_at) { Time.utc(2026, 11, 1) }
      let(:rate_card) { create(:rate_card, organization:) }

      let(:active_contract) { create(:contract, organization:, customer:, started_at:) }
      let(:terminated_contract) do
        create(:contract, organization:, customer:, started_at:, status: :terminated, terminated_at: Time.utc(2026, 11, 15))
      end
      let(:pending_contract) { create(:contract, organization:, customer:, started_at:, status: :pending) }
      let(:canceled_contract) { create(:contract, organization:, customer:, started_at:, status: :canceled) }
      let(:draft_contract) { create(:contract, organization:, customer:, started_at:, status: :draft) }
      let(:future_cursor_contract) { create(:contract, organization:, customer:, started_at:) }
      let(:empty_cursor_contract) { create(:contract, organization:, customer:, started_at:) }

      let(:active_card) { create(:contract_rate_card, organization:, contract: active_contract, rate_card:, effective_date: Date.new(2026, 11, 1), next_billing_at: timestamp) }
      let(:terminated_card) { create(:contract_rate_card, organization:, contract: terminated_contract, rate_card:, effective_date: Date.new(2026, 11, 1), next_billing_at: timestamp) }
      let(:pending_card) { create(:contract_rate_card, organization:, contract: pending_contract, rate_card:, effective_date: Date.new(2026, 11, 1), next_billing_at: timestamp) }
      let(:canceled_card) { create(:contract_rate_card, organization:, contract: canceled_contract, rate_card:, effective_date: Date.new(2026, 11, 1), next_billing_at: timestamp) }
      let(:draft_card) { create(:contract_rate_card, organization:, contract: draft_contract, rate_card:, effective_date: Date.new(2026, 11, 1), next_billing_at: timestamp) }
      let(:future_cursor_card) { create(:contract_rate_card, organization:, contract: future_cursor_contract, rate_card:, effective_date: Date.new(2026, 11, 1), next_billing_at: timestamp + 1.minute) }
      let(:empty_cursor_card) { create(:contract_rate_card, organization:, contract: empty_cursor_contract, rate_card:, effective_date: Date.new(2026, 11, 1), next_billing_at: timestamp) }

      around do |example|
        travel_to(timestamp) { example.run }
      end

      before do
        create(:rate_card_rate, organization:, rate_card:, effective_from: started_at)
        [active_card, terminated_card, pending_card, canceled_card, draft_card, future_cursor_card]
        empty_cursor_card.update!(next_billing_at: nil)
      end

      it "includes terminated cards with due coverage but excludes ineligible cursors and states" do
        expect(described_class.due_for_billing(timestamp)).to match_array([active_card, terminated_card])
      end
    end
  end

  describe "validations" do
    it { is_expected.to validate_presence_of(:billing_anchor_date) }
    it { is_expected.to validate_presence_of(:next_billing_at).on(:create) }
    it { is_expected.to validate_presence_of(:effective_date) }

    describe "billing_scope validation" do
      subject(:contract_rate_card) { build(:contract_rate_card, billing_scope:) }

      let(:billing_scope) { "invalid" }

      it "rejects an unknown scope without raising on assignment" do
        expect(contract_rate_card).not_to be_valid
        expect(contract_rate_card.errors.of_kind?(:billing_scope, :inclusion)).to be(true)
      end

      context "when the scope is nil" do
        let(:billing_scope) { nil }

        it "requires a scope" do
          expect(contract_rate_card).not_to be_valid
          expect(contract_rate_card.errors.of_kind?(:billing_scope, :inclusion)).to be(true)
        end
      end
    end

    describe "billing_timezone validation" do
      subject(:contract_rate_card) { build(:contract_rate_card, billing_timezone:) }

      let(:billing_timezone) { "Mars/Olympus_Mons" }

      it "rejects a value that is not an IANA timezone" do
        expect(contract_rate_card).not_to be_valid
        expect(contract_rate_card.errors.of_kind?(:billing_timezone, :invalid_timezone)).to be(true)
      end

      context "when the timezone is a known IANA zone" do
        let(:billing_timezone) { "Europe/Paris" }

        it { is_expected.to be_valid }
      end

      context "when the timezone is nil" do
        let(:billing_timezone) { nil }

        it { is_expected.to be_valid }
      end

      context "when the card has a captured timezone" do
        let(:card) { create(:contract_rate_card, billing_timezone: "Europe/Paris") }

        it "rejects replacing the captured timezone" do
          expect { card.update!(billing_timezone: "America/New_York") }.to raise_error(ActiveRecord::ReadonlyAttributeError)
          expect(card.reload.billing_timezone).to eq("Europe/Paris")
        end
      end

      context "when an existing row holds a value the validator would refuse" do
        let(:card) { build(:contract_rate_card, billing_timezone: "Legacy/Zone") }

        before { card.save!(validate: false) } # rubocop:disable Rails/SkipsModelValidations

        it "still saves a change of another attribute" do
          expect(card.reload.update(billing_anchor_date: Date.new(2026, 5, 1))).to be(true)
          expect(card.reload.billing_timezone).to eq("Legacy/Zone")
        end
      end
    end

    describe "active uniqueness per (contract, rate_card)" do
      let(:card) { create(:contract_rate_card) }
      let(:next_billing_at) { Time.utc(2027, 2, 1) }
      let(:effective_date) { Date.new(2027, 1, 1) }

      it "does not check an unchanged kept identity when updating the clock and effective date" do
        card

        queries = ActiveRecord::Base.uncached do
          capture_sql { card.update!(next_billing_at:, effective_date:) }
        end

        expect(queries.grep(/SELECT 1 AS one FROM "contract_rate_cards"/)).to be_empty
        expect(card.reload).to have_attributes(next_billing_at:, effective_date:)
      end

      it "rejects a second active row for the same contract and rate card" do
        existing = create(:contract_rate_card)
        duplicate = build(
          :contract_rate_card,
          organization: existing.organization,
          contract: existing.contract,
          rate_card: existing.rate_card
        )
        duplicate.valid?
        expect(duplicate.errors.where(:rate_card_id, :taken)).to be_present
      end

      it "allows a new row once the previous one is deleted" do
        existing = create(:contract_rate_card, deleted_at: Time.current)
        replacement = build(
          :contract_rate_card,
          organization: existing.organization,
          contract: existing.contract,
          rate_card: existing.rate_card
        )
        replacement.valid?
        expect(replacement.errors.where(:rate_card_id, :taken)).not_to be_present
      end

      context "when reassigning the rate card" do
        let(:other_card) { create(:contract_rate_card, organization: card.organization, contract: card.contract) }

        it "rejects the duplicated identity" do
          expect(other_card.update(rate_card: card.rate_card)).to be(false)
          expect(other_card.errors.of_kind?(:rate_card_id, :taken)).to be(true)
        end
      end

      context "when reassigning the contract" do
        let(:other_card) { create(:contract_rate_card, organization: card.organization, rate_card: card.rate_card) }

        it "rejects the duplicated identity" do
          expect(other_card.update(contract: card.contract)).to be(false)
          expect(other_card.errors.of_kind?(:rate_card_id, :taken)).to be(true)
        end
      end

      context "with a discarded row and a kept replacement" do
        let(:card) { create(:contract_rate_card, deleted_at: Time.current) }

        before { create(:contract_rate_card, organization: card.organization, contract: card.contract, rate_card: card.rate_card) }

        it "rejects restoration" do
          expect(card.update(deleted_at: nil)).to be(false)
          expect(card.errors.of_kind?(:rate_card_id, :taken)).to be(true)
        end

        it "still checks a discarded row's identity on unrelated updates" do
          expect(card.update(next_billing_at:)).to be(false)
          expect(card.errors.of_kind?(:rate_card_id, :taken)).to be(true)
        end
      end
    end
  end

  describe "billing_scope persistence" do
    let(:card) { create(:contract_rate_card, billing_scope: :segment) }

    it "persists the segment scope" do
      expect(card.reload.billing_scope).to eq("segment")
    end

    it "uses the database default when the scope is omitted from an insert" do
      attributes = card.attributes.except("id", "billing_scope").merge("deleted_at" => Time.current)
      inserted = described_class.unscoped.insert_all!([attributes], returning: %w[id]) # rubocop:disable Rails/SkipsModelValidations

      expect(described_class.with_discarded.find(inserted.first.fetch("id")).billing_scope).to eq("cycle")
    end

    context "when no scope is supplied" do
      let(:card) { create(:contract_rate_card) }

      it "persists the default cycle scope" do
        expect(card.reload.billing_scope).to eq("cycle")
      end
    end
  end

  describe "soft deletion" do
    let(:discarded_card) { create(:contract_rate_card) }

    before { discarded_card.discard! }

    it "hides discarded cards behind the default scope" do
      expect(discarded_card.deleted_at).to be_present
      expect(described_class.all).not_to include(discarded_card)
      expect(described_class.with_discarded).to include(discarded_card)
    end
  end

  describe "#cycle_closing_units?" do
    subject(:cycle_closing_units) { card.cycle_closing_units? }

    let(:card) { build(:contract_rate_card, rate_card:, billing_scope:) }
    let(:rate_card) { build(:rate_card, product:, billing_timing:) }
    let(:product) { build(:product, billable_metric: metric) }
    let(:metric) { build(:billable_metric, aggregation_type:) }
    let(:aggregation_type) { :max_agg }
    let(:billing_scope) { :cycle }
    let(:billing_timing) { :arrears }

    it { is_expected.to be(true) }

    context "with a Latest metric" do
      let(:aggregation_type) { :latest_agg }

      it { is_expected.to be(true) }
    end

    context "with another metric" do
      let(:aggregation_type) { :sum_agg }

      it { is_expected.to be(false) }
    end

    context "with segment billing" do
      let(:billing_scope) { :segment }

      it { is_expected.to be(false) }
    end

    context "with advance billing" do
      let(:billing_timing) { :advance }

      it { is_expected.to be(false) }
    end

    context "with a fixed product" do
      let(:product) { build(:product, :fixed) }

      it { is_expected.to be(false) }
    end
  end

  describe "#effective_date_in_billing_timezone" do
    subject(:effective_at) { card.effective_date_in_billing_timezone }

    let(:billing_entity) { build_stubbed(:billing_entity, timezone: "America/Los_Angeles") }
    let(:customer) { build_stubbed(:customer, timezone:, billing_entity:) }
    let(:contract) { build_stubbed(:contract, customer:) }
    let(:card) { build(:contract_rate_card, contract:, effective_date:, billing_timezone:) }
    let(:billing_timezone) { nil }
    let(:timezone) { "America/Los_Angeles" }
    let(:effective_date) { Date.new(2026, 11, 1) }

    around do |example|
      Time.use_zone("Asia/Tokyo") { example.run }
    end

    it "uses local midnight independently of the application timezone" do
      expect(effective_at).to eq(Time.utc(2026, 11, 1, 7))
      expect(effective_at.time_zone.name).to eq("America/Los_Angeles")
    end

    context "when daylight saving has ended" do
      let(:effective_date) { Date.new(2026, 11, 2) }

      it "uses the new UTC offset" do
        expect(effective_at).to eq(Time.utc(2026, 11, 2, 8))
      end
    end

    context "when the customer has no timezone" do
      let(:timezone) { nil }

      it "uses the billing entity's timezone" do
        expect(effective_at).to eq(Time.utc(2026, 11, 1, 7))
      end
    end

    context "when the card stores its billing timezone" do
      let(:billing_timezone) { "Europe/Paris" }

      it "uses midnight in the card's timezone, not the customer's" do
        expect(effective_at).to eq(Time.utc(2026, 10, 31, 23))
        expect(effective_at.time_zone.name).to eq("Europe/Paris")
      end
    end
  end

  describe "#applicable_billing_timezone" do
    subject(:card) { build(:contract_rate_card, contract:, billing_timezone:) }

    # The SQL copy of the rule must resolve the same timezone as the Ruby one.
    let(:sql_timezone) do
      card.save!
      described_class.joins(contract: {customer: :billing_entity}).where(id: card.id)
        .pick(Arel.sql(Utils::Timezone.billing_timezone_sql))
    end

    let(:organization) { create(:organization) }
    let(:billing_entity) { create(:billing_entity, organization:, timezone: "Asia/Tokyo") }
    let(:customer) { create(:customer, organization:, billing_entity:, timezone: "America/New_York") }
    let(:contract) { create(:contract, organization:, customer:) }
    let(:billing_timezone) { "Europe/Paris" }

    it "returns the stored timezone, not the customer's" do
      expect(card.applicable_billing_timezone).to eq("Europe/Paris")
      expect(sql_timezone).to eq("Europe/Paris")
    end

    context "when the card has no stored timezone" do
      let(:billing_timezone) { nil }

      it "falls back to the customer timezone" do
        expect(card.applicable_billing_timezone).to eq("America/New_York")
        expect(sql_timezone).to eq("America/New_York")
      end

      context "when the customer has no timezone" do
        let(:customer) { create(:customer, organization:, billing_entity:, timezone: nil) }

        it "falls back to the billing entity timezone" do
          expect(card.applicable_billing_timezone).to eq("Asia/Tokyo")
          expect(sql_timezone).to eq("Asia/Tokyo")
        end
      end
    end
  end

  describe "#inherited_billing_anchor?" do
    let(:card) { build(:contract_rate_card, effective_date: Date.new(2026, 10, 15), billing_anchor_date:, billing_timezone: "UTC") }

    context "with the contract's explicit anchor" do
      let(:billing_anchor_date) { Date.new(2026, 10, 1) }

      it { expect(card.inherited_billing_anchor?(Date.new(2026, 10, 1))).to be(true) }
    end

    context "with the card's own start day and no contract anchor" do
      let(:billing_anchor_date) { Date.new(2026, 10, 15) }

      it { expect(card.inherited_billing_anchor?(nil)).to be(true) }
    end

    context "with the card's own start day while the contract has an anchor" do
      let(:billing_anchor_date) { Date.new(2026, 10, 15) }

      it { expect(card.inherited_billing_anchor?(Date.new(2026, 10, 1))).to be(false) }
    end

    context "with any other day" do
      let(:billing_anchor_date) { Date.new(2026, 10, 5) }

      it { expect(card.inherited_billing_anchor?(nil)).to be(false) }
    end

    context "with the contract's start day on a card starting later" do
      let(:billing_anchor_date) { Date.new(2026, 10, 1) }

      it { expect(card.inherited_billing_anchor?(nil, contract_started_at: Time.utc(2026, 10, 1))).to be(true) }
    end

    context "with its own start day on a card starting later" do
      let(:billing_anchor_date) { Date.new(2026, 10, 15) }

      it { expect(card.inherited_billing_anchor?(nil, contract_started_at: Time.utc(2026, 10, 1))).to be(false) }
    end

    context "with another day on a card starting later" do
      let(:billing_anchor_date) { Date.new(2026, 10, 5) }

      it { expect(card.inherited_billing_anchor?(nil, contract_started_at: Time.utc(2026, 10, 1))).to be(false) }
    end

    context "with its own start day on a card without a stored timezone" do
      # Seeded in an earlier customer timezone, where the contract's start fell on the card's day.
      let(:card) { build(:contract_rate_card, effective_date: Date.new(2026, 10, 15), billing_anchor_date:, billing_timezone: nil) }
      let(:billing_anchor_date) { Date.new(2026, 10, 15) }

      it { expect(card.inherited_billing_anchor?(nil, contract_started_at: Time.utc(2026, 10, 14, 20))).to be(true) }
    end
  end

  describe "#periodic_billing_action" do
    let(:organization) { build(:organization) }
    let(:product) { build(:product, organization:) }
    let(:rate_card) do
      build(:rate_card, organization:, product:, billing_timing:, display_on_invoice:, regroup_paid_fees:)
    end
    let(:card) { build(:contract_rate_card, organization:, rate_card:) }
    let(:billing_timing) { :advance }
    let(:display_on_invoice) { false }
    let(:regroup_paid_fees) { nil }

    context "with a fixed product billed in advance" do
      let(:product) { build(:product, :fixed, organization:) }

      it do
        expect(card.periodic_billing_action).to eq("renew_fixed_advance")
        expect(card.needs_reconciliation?).to be(true)
        expect(card.regroups_paid_fees?).to be(false)
      end
    end

    context "with a fixed product billed in arrears" do
      let(:product) { build(:product, :fixed, organization:) }
      let(:billing_timing) { :arrears }

      it do
        expect(card.periodic_billing_action).to eq("close_fixed_arrears")
        expect(card.needs_reconciliation?).to be(false)
      end
    end

    context "with recurring metered charges displayed in advance" do
      let(:display_on_invoice) { true }
      let(:product) do
        metric = build(:sum_billable_metric, organization:, recurring: true)
        build(:product, organization:, billable_metric: metric)
      end

      it do
        expect(card.periodic_billing_action).to eq("renew_recurring_metered_advance")
        expect(card.needs_reconciliation?).to be(false)
      end

      context "when paid fees are also regrouped" do
        let(:regroup_paid_fees) { "invoice" }

        it do
          expect(card.periodic_billing_action).to eq("renew_recurring_metered_advance")
          expect(card.needs_reconciliation?).to be(false)
          expect(card.regroups_paid_fees?).to be(false)
        end
      end
    end

    context "with advance metered charges regrouped on the invoice" do
      let(:regroup_paid_fees) { "invoice" }

      it do
        expect(card.periodic_billing_action).to eq("regroup_paid_fees")
        expect(card.needs_reconciliation?).to be(false)
        expect(card.regroups_paid_fees?).to be(true)
      end
    end

    context "with metered charges in arrears" do
      let(:billing_timing) { :arrears }

      it do
        expect(card.periodic_billing_action).to eq("close_metered_arrears")
        expect(card.needs_reconciliation?).to be(false)
      end
    end

    it "returns nil for an unsupported metered advance configuration" do
      expect(card.periodic_billing_action).to be_nil
      expect(card.needs_reconciliation?).to be(false)
    end
  end

  describe "#next_billing_at" do
    subject(:next_billing_at) { card.next_billing_at }

    let(:organization) { create(:organization) }
    let(:customer) { create(:customer, organization:, timezone: "UTC") }
    let(:contract) { create(:contract, organization:, customer:, started_at: Time.utc(2026, 10, 6)) }
    let(:product) { create(:product, organization:) }
    let(:rate_card) do
      create(
        :rate_card,
        organization:,
        product:,
        billing_timing:,
        display_on_invoice:,
        regroup_paid_fees:
      )
    end
    let(:billing_timing) { :advance }
    let(:display_on_invoice) { false }
    let(:regroup_paid_fees) { nil }
    let(:card) do
      create(
        :contract_rate_card,
        organization:,
        contract:,
        rate_card:,
        effective_date: Date.new(2026, 10, 6),
        billing_anchor_date: Date.new(2026, 10, 6)
      )
    end

    before do
      create(
        :rate_card_rate,
        organization:,
        rate_card:,
        effective_from: Time.utc(2026, 10, 6),
        billing_interval_unit: :day,
        billing_interval_count: 1
      )
      card.update!(next_billing_at: nil)
    end

    around do |example|
      travel_to(Time.utc(2026, 10, 7, 8, 11)) { example.run }
    end

    it "does not derive a cursor for event-only advance metered fees" do
      expect(next_billing_at).to be_nil
    end

    context "when a regular advance schedule has no operation yet" do
      let(:product) { create(:product, :fixed, organization:) }
      let(:display_on_invoice) { true }

      it "does not invent a cursor before scheduling" do
        expect(next_billing_at).to be_nil
      end
    end

    context "when cancelled operations exist" do
      let(:product) { create(:product, :fixed, organization:) }
      let(:display_on_invoice) { true }
      let(:cancelled_operation) do
        create(
          :billing_operation, organization:, customer:, contract_rate_card: card,
          billing_at: Time.utc(2026, 10, 7), target_cycle_started_at: Time.utc(2026, 10, 7),
          cancelled_at: Time.utc(2026, 10, 7),
          cancellation_reason: :contract_termination
        )
      end

      context "when a pending operation also exists" do
        before do
          cancelled_operation
          create(
            :billing_operation, organization:, customer:, contract_rate_card: card,
            action_type: "reconcile_advance_coverage", billing_at: Time.utc(2026, 10, 9), target_cycle_started_at: Time.utc(2026, 10, 8)
          )
          card.update!(next_billing_at: Time.utc(2026, 10, 10))
        end

        it "returns the periodic cursor independently of pending reconciliations" do
          expect(next_billing_at).to eq(Time.utc(2026, 10, 10))
        end
      end

      context "when only cancelled operations exist" do
        before { cancelled_operation }

        it "does not treat the cancelled chain as a pending due date or reseed it" do
          expect(next_billing_at).to be_nil
        end
      end
    end
  end

  describe "#starts_before_contract_end?" do
    subject(:starts_before_contract_end) { card.starts_before_contract_end? }

    let(:card) { described_class.new(effective_date: Date.new(2026, 12, 15), contract:) }
    let(:customer) { build_stubbed(:customer, timezone: "America/New_York") }
    let(:contract) { build_stubbed(:contract, customer:, ended_at:, terminated_at:) }
    let(:ended_at) { nil }
    let(:terminated_at) { nil }

    it { is_expected.to be(true) }

    context "when the contract ends after the card's start" do
      let(:ended_at) { Time.utc(2026, 12, 15, 6) }

      it { is_expected.to be(true) }
    end

    context "when the contract ends at the card's start in the customer timezone" do
      let(:ended_at) { Time.utc(2026, 12, 15, 5) }

      it { is_expected.to be(false) }
    end

    context "when a termination ends the contract before the card's start" do
      let(:ended_at) { Time.utc(2027, 1, 1) }
      let(:terminated_at) { Time.utc(2026, 12, 1) }

      it { is_expected.to be(false) }
    end
  end

  describe "#requires_termination_billing?" do
    subject(:requires_termination_billing) { card.requires_termination_billing?(timestamp:) }

    let(:card) { described_class.new(next_billing_at:, effective_date:, contract:, billing_timezone:) }
    let(:billing_timezone) { nil }
    let(:customer) { build_stubbed(:customer, timezone:) }
    let(:contract) { build_stubbed(:contract, customer:, ended_at:, terminated_at:) }
    let(:timezone) { "UTC" }
    let(:effective_date) { Date.new(2026, 1, 1) }
    let(:ended_at) { nil }
    let(:terminated_at) { nil }
    let(:timestamp) { Time.utc(2026, 1, 15) }
    let(:next_billing_at) { Time.utc(2026, 2, 1) }
    let(:action) { BillingOperation::ACTION_TYPES.fetch(:close_fixed_arrears) }

    before { allow(card).to receive(:periodic_billing_action).and_return(action) }

    %i[close_fixed_arrears close_metered_arrears regroup_paid_fees].each do |action_name|
      context "with #{action_name}" do
        let(:action) { BillingOperation::ACTION_TYPES.fetch(action_name) }

        it { is_expected.to be(true) }
      end
    end

    %i[renew_fixed_advance renew_recurring_metered_advance].each do |action_name|
      context "with #{action_name}" do
        let(:action) { BillingOperation::ACTION_TYPES.fetch(action_name) }

        it { is_expected.to be(false) }
      end
    end

    context "without a periodic action" do
      let(:action) { nil }

      it { is_expected.to be(false) }
    end

    context "without a cursor" do
      let(:next_billing_at) { nil }

      it { is_expected.to be(false) }
    end

    context "when billing is due at termination" do
      let(:next_billing_at) { timestamp }

      it { is_expected.to be(false) }
    end

    context "when billing is overdue" do
      let(:next_billing_at) { timestamp - 1.second }

      it { is_expected.to be(false) }
    end

    context "when the card starts at termination" do
      let(:effective_date) { Date.new(2026, 1, 15) }

      it { is_expected.to be(false) }
    end

    context "when the card starts after termination" do
      let(:effective_date) { Date.new(2026, 1, 16) }

      it { is_expected.to be(false) }
    end

    context "when the planned end is before the card starts" do
      let(:ended_at) { Time.utc(2025, 12, 31) }

      it { is_expected.to be(false) }
    end

    context "when the recorded termination is before the card starts" do
      let(:terminated_at) { Time.utc(2025, 12, 31) }

      it { is_expected.to be(false) }
    end

    context "with a customer-local start date" do
      let(:timezone) { "America/Los_Angeles" }
      let(:effective_date) { Date.new(2026, 1, 15) }
      let(:timestamp) { Time.utc(2026, 1, 15, 7) }

      it { is_expected.to be(false) }

      context "when termination is after local midnight" do
        let(:timestamp) { Time.utc(2026, 1, 15, 9) }

        it { is_expected.to be(true) }
      end
    end

    context "when the card stores a timezone other than the customer's" do
      let(:billing_timezone) { "Asia/Tokyo" }
      let(:effective_date) { Date.new(2026, 1, 15) }
      let(:timestamp) { Time.utc(2026, 1, 14, 20) } # after Jan 15 00:00 in Tokyo (Jan 14 15:00Z)

      it { is_expected.to be(true) }

      context "when the card's own midnight is after termination" do
        let(:billing_timezone) { "America/Los_Angeles" }
        let(:timezone) { "Asia/Tokyo" }
        let(:timestamp) { Time.utc(2026, 1, 15, 7) } # Jan 15 00:00 in Los Angeles is 08:00Z

        it { is_expected.to be(false) }
      end
    end
  end

  describe "#edit_error_code" do
    it "is nil while the contract is pending" do
      card = create(:contract_rate_card, contract: create(:contract, :pending))
      expect(card.edit_error_code).to be_nil
    end

    it "is contract_locked once the contract is active" do
      card = create(:contract_rate_card, contract: create(:contract))
      expect(card.edit_error_code).to eq("contract_locked")
    end
  end
end
