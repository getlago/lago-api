# frozen_string_literal: true

require "rails_helper"

describe CatalogWalletCreditAllocation do
  subject(:allocation) { build(:catalog_wallet_credit_allocation) }

  it_behaves_like "paper_trail traceable"

  it_behaves_like "a catalog code", :catalog_wallet_credit_allocation

  context "when the grant clock moves", versioning: true do
    let(:credit_allocation) { create(:catalog_wallet_credit_allocation, next_grant_at: Time.utc(2026, 11, 1)) }

    it "records no version for the clock alone" do
      expect { credit_allocation.update!(next_grant_at: Time.utc(2026, 12, 1)) }
        .not_to change { credit_allocation.versions.count }
    end

    it "records an edit made with it, and its snapshot keeps the clock" do
      expect { credit_allocation.update!(next_grant_at: Time.utc(2026, 12, 1), credit_amount_cents: 7_000) }
        .to change { credit_allocation.versions.count }.by(1)

      version = credit_allocation.versions.last
      expect(version.changeset.keys).to include("credit_amount_cents")
      expect(version.reify.next_grant_at).to eq(Time.utc(2026, 11, 1))
    end
  end

  describe "enums" do
    it do
      expect(allocation).to define_enum_for(:trigger)
        .backed_by_column_of_type(:enum)
        .validating
        .with_values(billing_cycle: "billing_cycle", ongoing_balance: "ongoing_balance")
    end
  end

  describe "associations" do
    it do
      expect(allocation).to belong_to(:organization)
      expect(allocation).to belong_to(:catalog_wallet)
      expect(allocation).to have_many(:transactions).class_name("CatalogWalletTransaction").with_foreign_key(:credit_allocation_id).inverse_of(:credit_allocation)
      expect(allocation).to belong_to(:product).optional
      expect(allocation).to belong_to(:product_filter).optional
    end
  end

  describe "Scopes" do
    describe ".due_for_grant" do
      let(:timestamp) { Time.utc(2027, 3, 15, 0, 12) }

      let(:due_credit_allocation) { create(:catalog_wallet_credit_allocation, next_grant_at: timestamp) }
      let(:overdue_credit_allocation) { create(:catalog_wallet_credit_allocation, next_grant_at: timestamp - 1.month) }
      let(:later_credit_allocation) { create(:catalog_wallet_credit_allocation, next_grant_at: timestamp + 1.minute) }
      let(:unscheduled_credit_allocation) { create(:catalog_wallet_credit_allocation, next_grant_at: nil) }
      let(:ongoing_balance_credit_allocation) do
        create(:catalog_wallet_credit_allocation, :ongoing_balance, next_grant_at: timestamp - 1.day)
      end
      let(:discarded_credit_allocation) do
        create(:catalog_wallet_credit_allocation, next_grant_at: timestamp - 1.day, deleted_at: 1.day.ago)
      end

      before do
        [
          due_credit_allocation,
          overdue_credit_allocation,
          later_credit_allocation,
          unscheduled_credit_allocation,
          ongoing_balance_credit_allocation,
          discarded_credit_allocation
        ]
      end

      it "returns the kept billing cycle credit allocations due at or before the timestamp" do
        expect(described_class.due_for_grant(timestamp)).to match_array([due_credit_allocation, overdue_credit_allocation])
      end
    end

    describe ".naming_slice_of" do
      let(:catalog_wallet) { create(:catalog_wallet) }
      let(:organization) { catalog_wallet.organization }
      let(:product) { create(:product, organization:) }
      let(:product_filter) { create(:product_filter, organization:, product:) }
      let(:product_allocation) { create(:catalog_wallet_credit_allocation, organization:, catalog_wallet:, product:) }
      let(:filter_allocation) { create(:catalog_wallet_credit_allocation, organization:, catalog_wallet:, product: nil, product_filter:) }
      let(:other_product_allocation) { create(:catalog_wallet_credit_allocation, organization:, catalog_wallet:, product: create(:product, organization:)) }
      let(:ongoing_balance_allocation) { create(:catalog_wallet_credit_allocation, :ongoing_balance, organization:, catalog_wallet:) }
      let(:allocations) { described_class.where(catalog_wallet:).naming_slice_of(rate_card) }

      before do
        product_allocation
        filter_allocation
        other_product_allocation
        ongoing_balance_allocation
      end

      context "with a product rate card" do
        let(:rate_card) { create(:rate_card, organization:, product:) }

        it "returns the credit allocation naming the product only" do
          expect(allocations).to eq([product_allocation])
        end
      end

      context "with a filter rate card" do
        let(:rate_card) { create(:rate_card, organization:, product:, product_filter:) }

        it "returns the credit allocation naming the filter only" do
          expect(allocations).to eq([filter_allocation])
        end
      end
    end

    describe ".with_granted_billing_cycles" do
      let(:catalog_wallet) { create(:catalog_wallet) }
      let(:granted) { create(:catalog_wallet_credit_allocation, catalog_wallet:, organization: catalog_wallet.organization) }
      let(:never_granted) { create(:catalog_wallet_credit_allocation, catalog_wallet:, organization: catalog_wallet.organization) }
      let(:cycle_start) { Time.zone.parse("2026-09-01T00:00:00Z") }
      let(:allocations) { described_class.with_granted_billing_cycles.where(catalog_wallet:) }

      before do
        attributes = {catalog_wallet:, organization: catalog_wallet.organization, credit_allocation: granted}
        create(:catalog_wallet_transaction, :billing_cycle_grant, **attributes, source_cycle_started_at: cycle_start)
        create(:catalog_wallet_transaction, :billing_cycle_grant, :pending, **attributes, source_cycle_started_at: cycle_start + 1.month)
        create(:catalog_wallet_transaction, :billing_cycle_grant, :failed, **attributes, source_cycle_started_at: cycle_start + 2.months)
        create(:catalog_wallet_transaction, :billing_cycle_grant, :failed, catalog_wallet:, organization: catalog_wallet.organization,
          credit_allocation: never_granted)
      end

      it "counts the grants of each credit allocation that did not fail, in the credit allocations' own query" do
        statements = capture_sql { allocations.to_a }

        expect(allocations.to_h { [it.id, it.granted_billing_cycles] }).to eq(granted.id => 2, never_granted.id => 0)
        expect(statements.size).to eq(1)
      end
    end
  end

  describe "validations" do
    it do
      expect(allocation).to validate_presence_of(:code)
      expect(allocation).to validate_length_of(:code).is_at_most(255)
      expect(allocation).to validate_numericality_of(:credit_amount_cents).only_integer.is_greater_than(0)
      expect(allocation).to validate_inclusion_of(:priority).in_range(1..50)
      expect(allocation).to validate_numericality_of(:billing_cycles).only_integer.is_greater_than(0).allow_nil
      expect(allocation).to validate_numericality_of(:threshold_amount_cents).only_integer.is_greater_than_or_equal_to(0).allow_nil
      expect(allocation).to validate_numericality_of(:purchase_amount_cents).only_integer.is_greater_than_or_equal_to(0).allow_nil
      expect(build(:catalog_wallet_credit_allocation, :ongoing_balance)).to be_valid
    end

    describe "code uniqueness" do
      let(:existing) { create(:catalog_wallet_credit_allocation, code: "allowance") }

      it "rejects a code already kept on the wallet" do
        duplicate = build(:catalog_wallet_credit_allocation, catalog_wallet: existing.catalog_wallet, code: "allowance")

        expect(duplicate.tap(&:valid?).errors.where(:code, :taken)).to be_present
      end
    end

    describe "billing cycle source" do
      it "rejects a rule with no source" do
        expect(build(:catalog_wallet_credit_allocation, product: nil).tap(&:valid?).errors)
          .to be_added(:base, :exactly_one_source_required)
      end

      it "rejects a rule with two sources" do
        expect(build(:catalog_wallet_credit_allocation, product_filter: create(:product_filter)).tap(&:valid?).errors)
          .to be_added(:base, :exactly_one_source_required)
      end
    end

    describe "ongoing balance fields" do
      it "requires them on an ongoing balance rule" do
        rule = build(
          :catalog_wallet_credit_allocation,
          :ongoing_balance,
          threshold_amount_cents: nil,
          purchase_amount_cents: nil,
          invoice_requires_successful_payment: nil
        )

        expect(rule.tap(&:valid?).errors.to_hash).to eq(
          threshold_amount_cents: ["value_is_mandatory"],
          purchase_amount_cents: ["value_is_mandatory"],
          invoice_requires_successful_payment: ["value_is_invalid"]
        )
      end

      it "refuses them on a billing cycle rule" do
        rule = build(
          :catalog_wallet_credit_allocation,
          threshold_amount_cents: 0,
          purchase_amount_cents: 0,
          invoice_requires_successful_payment: false
        )

        expect(rule.tap(&:valid?).errors.to_hash).to eq(
          threshold_amount_cents: ["value_must_be_blank"],
          purchase_amount_cents: ["value_must_be_blank"],
          invoice_requires_successful_payment: ["value_must_be_blank"]
        )
      end
    end

    describe "billing cycle fields" do
      it "refuses them on an ongoing balance rule" do
        rule = build(
          :catalog_wallet_credit_allocation,
          :ongoing_balance,
          product: create(:product),
          product_filter: create(:product_filter),
          billing_cycles: 3
        )

        expect(rule.tap(&:valid?).errors.to_hash).to eq(
          product: ["value_must_be_blank"],
          product_filter: ["value_must_be_blank"],
          billing_cycles: ["value_must_be_blank"]
        )
      end
    end
  end

  describe "database constraints" do
    it "refuses a rule capped at zero billing cycles" do
      rule = build(:catalog_wallet_credit_allocation, billing_cycles: 0)

      expect { rule.save!(validate: false) }
        .to raise_error(ActiveRecord::StatementInvalid, /catalog_wallet_credit_allocations_billing_cycles_positive/)
    end

    it "refuses a rule that adds no credit" do
      rule = build(:catalog_wallet_credit_allocation, credit_amount_cents: 0)

      expect { rule.save!(validate: false) }
        .to raise_error(ActiveRecord::StatementInvalid, /catalog_wallet_credit_allocations_credit_amount_positive/)
    end

    it "refuses a billing cycle rule with a threshold" do
      rule = build(:catalog_wallet_credit_allocation, threshold_amount_cents: 0)

      expect { rule.save!(validate: false) }
        .to raise_error(ActiveRecord::StatementInvalid, /catalog_wallet_credit_allocations_trigger_fields/)
    end

    it "refuses an ongoing balance rule with a product" do
      rule = build(:catalog_wallet_credit_allocation, :ongoing_balance, product: create(:product))

      expect { rule.save!(validate: false) }
        .to raise_error(ActiveRecord::StatementInvalid, /catalog_wallet_credit_allocations_trigger_fields/)
    end

    it "refuses a second kept ongoing balance rule on the wallet" do
      existing = create(:catalog_wallet_credit_allocation, :ongoing_balance)
      second = build(:catalog_wallet_credit_allocation, :ongoing_balance, catalog_wallet: existing.catalog_wallet)

      expect { second.save!(validate: false) }.to raise_error(ActiveRecord::RecordNotUnique)
    end
  end

  describe "#product_code" do
    subject(:allocation) { build(:catalog_wallet_credit_allocation, product:) }

    let(:product) { build(:product, code: "gpu") }

    it "returns the code of the credit allocation's product" do
      expect(allocation.product_code).to eq("gpu")
    end

    context "with a product filter credit allocation" do
      subject(:allocation) do
        build(:catalog_wallet_credit_allocation, product: nil, product_filter: build(:product_filter, product:))
      end

      it "returns the code of the filter's product" do
        expect(allocation.product_code).to eq("gpu")
      end
    end

    context "with an ongoing balance credit allocation" do
      subject(:allocation) { build(:catalog_wallet_credit_allocation, :ongoing_balance) }

      it "returns nil" do
        expect(allocation.product_code).to be_nil
      end
    end
  end

  describe "#product_filter_code" do
    subject(:allocation) do
      build(:catalog_wallet_credit_allocation, product: nil, product_filter: build(:product_filter, code: "eu_west"))
    end

    it "returns the code of the credit allocation's product filter" do
      expect(allocation.product_filter_code).to eq("eu_west")
    end

    context "with a product credit allocation" do
      subject(:allocation) { build(:catalog_wallet_credit_allocation) }

      it "returns nil" do
        expect(allocation.product_filter_code).to be_nil
      end
    end
  end

  describe "#granted_billing_cycles" do
    let(:catalog_wallet) { create(:catalog_wallet) }
    let(:allocation) { create(:catalog_wallet_credit_allocation, catalog_wallet:, organization: catalog_wallet.organization, billing_cycles: 3) }
    let(:cycle_start) { Time.zone.parse("2026-09-01T00:00:00Z") }

    before do
      attributes = {catalog_wallet:, organization: catalog_wallet.organization, credit_allocation: allocation}
      create(:catalog_wallet_transaction, :billing_cycle_grant, **attributes, source_cycle_started_at: cycle_start)
      create(:catalog_wallet_transaction, :billing_cycle_grant, :pending, **attributes, source_cycle_started_at: cycle_start + 1.month)
      create(:catalog_wallet_transaction, :billing_cycle_grant, :failed, **attributes, source_cycle_started_at: cycle_start + 2.months)
    end

    it "counts the grants that did not fail" do
      expect(allocation.granted_billing_cycles).to eq(2) # settled + pending, the failed grant left out
    end

    it "counts a grant made after a first read" do
      expect(allocation.granted_billing_cycles).to eq(2) # settled + pending

      create(:catalog_wallet_transaction, :billing_cycle_grant, catalog_wallet:, organization: catalog_wallet.organization,
        credit_allocation: allocation, source_cycle_started_at: cycle_start + 3.months)

      expect(allocation.granted_billing_cycles).to eq(3) # settled + pending + the new grant
      expect(allocation.remaining_billing_cycles).to eq(0) # 3 billing cycles - 3 grants
    end

    it "derives the remaining cycles from a count already read, without counting again" do
      remaining_billing_cycles = nil

      statements = capture_sql { remaining_billing_cycles = allocation.remaining_billing_cycles(2) }

      expect(remaining_billing_cycles).to eq(1) # 3 billing cycles - 2 grants
      expect(statements).to be_empty
    end

    context "when the count is preloaded" do
      let(:preloaded) { described_class.with_granted_billing_cycles.find(allocation.id) }

      it "reads the preloaded count without a query" do
        allocation = preloaded
        granted_billing_cycles = nil

        statements = capture_sql { granted_billing_cycles = allocation.granted_billing_cycles }

        expect(granted_billing_cycles).to eq(2)
        expect(statements).to be_empty
      end
    end

    context "with an ongoing balance credit allocation" do
      let(:allocation) { create(:catalog_wallet_credit_allocation, :ongoing_balance, catalog_wallet:, organization: catalog_wallet.organization) }

      it "returns nil" do
        expect(allocation.granted_billing_cycles).to be_nil
      end
    end
  end

  describe "#remaining_billing_cycles" do
    let(:catalog_wallet) { create(:catalog_wallet) }
    let(:allocation) { create(:catalog_wallet_credit_allocation, catalog_wallet:, organization: catalog_wallet.organization, billing_cycles:) }
    let(:billing_cycles) { 3 }
    let(:cycle_start) { Time.zone.parse("2026-09-01T00:00:00Z") }

    before do
      attributes = {catalog_wallet:, organization: catalog_wallet.organization, credit_allocation: allocation}
      create(:catalog_wallet_transaction, :billing_cycle_grant, **attributes, source_cycle_started_at: cycle_start)
      create(:catalog_wallet_transaction, :billing_cycle_grant, **attributes, source_cycle_started_at: cycle_start + 1.month)
    end

    it "returns the billing cycles left to grant" do
      expect(allocation.remaining_billing_cycles).to eq(1) # 3 billing cycles - 2 grants
    end

    context "when more cycles were granted than the credit allocation now allows" do
      let(:billing_cycles) { 1 }

      it "returns 0" do
        expect(allocation.remaining_billing_cycles).to eq(0) # 1 billing cycle - 2 grants, floored at 0
      end
    end

    context "with unlimited billing cycles" do
      let(:billing_cycles) { nil }

      it "returns nil" do
        expect(allocation.remaining_billing_cycles).to be_nil
      end
    end

    context "with an ongoing balance credit allocation" do
      let(:allocation) { create(:catalog_wallet_credit_allocation, :ongoing_balance, catalog_wallet:, organization: catalog_wallet.organization) }

      it "returns nil" do
        expect(allocation.remaining_billing_cycles).to be_nil
      end
    end
  end
end
