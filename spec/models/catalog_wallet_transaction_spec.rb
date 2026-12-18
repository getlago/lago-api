# frozen_string_literal: true

require "rails_helper"

describe CatalogWalletTransaction do
  subject(:transaction) { build(:catalog_wallet_transaction) }

  it_behaves_like "paper_trail traceable"

  describe "enums" do
    it do
      expect(transaction).to define_enum_for(:direction)
        .backed_by_column_of_type(:enum)
        .validating
        .with_values(inbound: "inbound", outbound: "outbound")
      expect(transaction).to define_enum_for(:status)
        .backed_by_column_of_type(:enum)
        .validating
        .with_values(pending: "pending", settled: "settled", failed: "failed")
      expect(transaction).to define_enum_for(:reason)
        .backed_by_column_of_type(:enum)
        .validating
        .with_values(
          top_up: "top_up",
          credit_allocation: "credit_allocation",
          invoice_void: "invoice_void",
          invoice_application: "invoice_application",
          void: "void"
        )
      expect(transaction).to define_enum_for(:allocation_type)
        .backed_by_column_of_type(:enum)
        .validating(allowing_nil: true)
        .with_values(billing_cycle: "billing_cycle", ongoing_balance: "ongoing_balance")
        .with_prefix
    end
  end

  describe "associations" do
    it do
      expect(transaction).to belong_to(:organization)
      expect(transaction).to belong_to(:catalog_wallet)
      expect(transaction).to belong_to(:credit_allocation).class_name("CatalogWalletCreditAllocation").optional
      expect(transaction).to belong_to(:invoice).optional
      expect(transaction).to have_many(:consumptions)
        .class_name("CatalogWalletConsumption").with_foreign_key(:inbound_transaction_id).inverse_of(:inbound_transaction)
      expect(transaction).to have_many(:fundings)
        .class_name("CatalogWalletConsumption").with_foreign_key(:outbound_transaction_id).inverse_of(:outbound_transaction)
      expect(transaction).to have_one(:metadata).class_name("Metadata::ItemMetadata").dependent(:destroy)
    end
  end

  describe "Scopes" do
    describe ".spendable" do
      let(:catalog_wallet) { create(:catalog_wallet) }
      let(:spendable) { create(:catalog_wallet_transaction, catalog_wallet:) }

      before do
        spendable
        create(:catalog_wallet_transaction, :pending, catalog_wallet:)
        create(:catalog_wallet_transaction, :failed, catalog_wallet:)
        create(:catalog_wallet_transaction, catalog_wallet:, remaining_credit_amount_cents: 0)
        create(:catalog_wallet_transaction, :invoice_application, catalog_wallet:)
      end

      it "returns the settled inbound entries with credit left" do
        expect(catalog_wallet.transactions.spendable).to eq([spendable])
      end
    end

    describe ".counted_grants" do
      let(:catalog_wallet) { create(:catalog_wallet) }
      let(:rule) { create(:catalog_wallet_credit_allocation, catalog_wallet:, organization: catalog_wallet.organization) }
      let(:cycle_start) { Time.zone.parse("2026-09-01T00:00:00Z") }
      let(:settled_grant) do
        create(:catalog_wallet_transaction, :billing_cycle_grant, catalog_wallet:, credit_allocation: rule, source_cycle_started_at: cycle_start)
      end
      let(:pending_grant) do
        create(:catalog_wallet_transaction, :billing_cycle_grant, :pending, catalog_wallet:, credit_allocation: rule,
          source_cycle_started_at: cycle_start + 1.month)
      end
      let(:voided_grant) do
        create(:catalog_wallet_transaction, :billing_cycle_grant, catalog_wallet:, credit_allocation: rule,
          source_cycle_started_at: cycle_start + 2.months, remaining_credit_amount_cents: 0)
      end

      before do
        settled_grant
        pending_grant
        create(:catalog_wallet_transaction, :billing_cycle_grant, :failed, catalog_wallet:, credit_allocation: rule,
          source_cycle_started_at: cycle_start + 3.months)
        void = create(:catalog_wallet_transaction, catalog_wallet:, direction: "outbound", reason: "void",
          purchase_amount_cents: nil, remaining_credit_amount_cents: nil)
        create(:catalog_wallet_consumption, inbound_transaction: voided_grant, outbound_transaction: void, fee: nil, credit_amount_cents: 10_000)
        create(:catalog_wallet_transaction, catalog_wallet:)
      end

      it "returns the credit allocation entries that did not fail, voided ones included" do
        expect(catalog_wallet.transactions.counted_grants).to match_array([settled_grant, pending_grant, voided_grant])
      end
    end

    describe ".paid" do
      let(:catalog_wallet) { create(:catalog_wallet) }
      let(:paid) { create(:catalog_wallet_transaction, catalog_wallet:, purchase_amount_cents: 4_200) }

      before do
        paid
        create(:catalog_wallet_transaction, catalog_wallet:, purchase_amount_cents: 0)
        create(:catalog_wallet_transaction, :invoice_application, catalog_wallet:)
      end

      it "returns the entries bought for a price" do
        expect(catalog_wallet.transactions.paid).to eq([paid])
      end
    end

    describe ".automatic_paid" do
      let(:catalog_wallet) { create(:catalog_wallet) }
      let(:credit_allocation) { create(:catalog_wallet_credit_allocation, :ongoing_balance, catalog_wallet:) }
      let(:automatic_paid) { create(:catalog_wallet_transaction, :ongoing_balance, :failed, catalog_wallet:, credit_allocation:) }

      before do
        automatic_paid
        create(:catalog_wallet_transaction, :ongoing_balance, catalog_wallet:, credit_allocation:, purchase_amount_cents: 0)
        create(:catalog_wallet_transaction, catalog_wallet:, purchase_amount_cents: 4_200)
        create(:catalog_wallet_transaction, :billing_cycle_grant, catalog_wallet:, purchase_amount_cents: 4_200)
      end

      it "returns the inbound ongoing-balance entries bought for a price" do
        expect(catalog_wallet.transactions.automatic_paid).to eq([automatic_paid])
      end
    end

    describe ".in_spending_order" do
      let(:catalog_wallet) { create(:catalog_wallet) }
      let(:bought) { create(:catalog_wallet_transaction, catalog_wallet:, purchase_amount_cents: 8_000, created_at: 3.days.ago) }
      let(:free) { create(:catalog_wallet_transaction, catalog_wallet:, created_at: 2.days.ago) }
      let(:first_priority) { create(:catalog_wallet_transaction, catalog_wallet:, priority: 10, purchase_amount_cents: 8_000) }
      let(:newer_free) { create(:catalog_wallet_transaction, catalog_wallet:, created_at: 1.day.ago) }

      it "orders by priority, then free credit before bought credit, then oldest first" do
        expect(catalog_wallet.transactions.in_spending_order).to eq([first_priority, free, newer_free, bought])
      end

      context "when joined with the credit allocation" do
        let(:grant) { create(:catalog_wallet_transaction, :billing_cycle_grant, catalog_wallet:) }

        it "orders by the entry's own purchase amount" do
          expect(catalog_wallet.transactions.joins(:credit_allocation).in_spending_order).to eq([grant])
        end
      end
    end
  end

  describe "validations" do
    it do
      expect(transaction).to validate_inclusion_of(:priority).in_range(1..50)
      expect(transaction).to validate_numericality_of(:credit_amount_cents).only_integer.is_greater_than(0)
      expect(transaction).to validate_numericality_of(:purchase_amount_cents).only_integer.is_greater_than_or_equal_to(0).allow_nil
      expect(build(:catalog_wallet_transaction, :billing_cycle_grant)).to be_valid
      expect(build(:catalog_wallet_transaction, :invoice_application)).to be_valid
    end

    describe "remaining credit validation" do
      it { is_expected.to validate_numericality_of(:remaining_credit_amount_cents).only_integer.is_greater_than_or_equal_to(0).allow_nil }

      it "rejects more than the credit amount" do
        transaction = build(:catalog_wallet_transaction, remaining_credit_amount_cents: 10_001)

        expect(transaction.tap(&:valid?).errors.where(:remaining_credit_amount_cents, :less_than_or_equal_to)).to be_present
      end
    end
  end

  describe "database constraints" do
    def save_unvalidated(*traits, **attributes)
      build(:catalog_wallet_transaction, *traits, **attributes).save!(validate: false)
    end

    it "refuses a remaining credit below zero" do
      expect { save_unvalidated(remaining_credit_amount_cents: -1) }
        .to raise_error(ActiveRecord::StatementInvalid, /catalog_wallet_transactions_remaining_non_negative/)
    end

    it "refuses a remaining credit above the credit amount" do
      expect { save_unvalidated(remaining_credit_amount_cents: 10_001) }
        .to raise_error(ActiveRecord::StatementInvalid, /catalog_wallet_transactions_remaining_within_credit/)
    end

    it "refuses an allocation type on an entry that no rule made" do
      expect { save_unvalidated(allocation_type: "ongoing_balance") }
        .to raise_error(ActiveRecord::StatementInvalid, /catalog_wallet_transactions_allocation_fields/)
    end

    it "refuses a remaining credit on an outbound entry" do
      expect { save_unvalidated(:invoice_application, remaining_credit_amount_cents: 0) }
        .to raise_error(ActiveRecord::StatementInvalid, /catalog_wallet_transactions_direction_fields/)
    end

    it "refuses a failed entry without a failure date" do
      expect { save_unvalidated(:failed, failed_at: nil) }
        .to raise_error(ActiveRecord::StatementInvalid, /catalog_wallet_transactions_failed_at_with_status/)
    end

    it "refuses a failure date on an entry that did not fail" do
      expect { save_unvalidated(failed_at: Time.current) }
        .to raise_error(ActiveRecord::StatementInvalid, /catalog_wallet_transactions_failed_at_with_status/)
    end

    it "accepts a failed entry with its failure date" do
      expect(create(:catalog_wallet_transaction, :failed)).to be_persisted
    end

    it "refuses a second grant for the same rule and cycle" do
      grant = create(:catalog_wallet_transaction, :billing_cycle_grant)

      expect { save_unvalidated(:billing_cycle_grant, catalog_wallet: grant.catalog_wallet, credit_allocation: grant.credit_allocation) }
        .to raise_error(ActiveRecord::RecordNotUnique, /index_catalog_wallet_transactions_on_grant_occurrence/)
    end

    it "refuses a second pending ongoing-balance purchase on the wallet" do
      rule = create(:catalog_wallet_credit_allocation, :ongoing_balance)
      attributes = {catalog_wallet: rule.catalog_wallet, credit_allocation: rule, reason: "credit_allocation", allocation_type: "ongoing_balance"}
      create(:catalog_wallet_transaction, :pending, **attributes)

      expect { save_unvalidated(:pending, **attributes) }
        .to raise_error(ActiveRecord::RecordNotUnique, /index_catalog_wallet_transactions_one_pending_ongoing_balance/)
    end

    it "refuses an external id already used on the wallet" do
      existing = create(:catalog_wallet_transaction, external_id: "top-up-1")

      expect { save_unvalidated(catalog_wallet: existing.catalog_wallet, external_id: "top-up-1") }
        .to raise_error(ActiveRecord::RecordNotUnique, /index_catalog_wallet_transactions_on_wallet_and_external_id/)
    end

    it "accepts an external id used on another wallet" do
      create(:catalog_wallet_transaction, external_id: "top-up-1")

      expect(create(:catalog_wallet_transaction, external_id: "top-up-1")).to be_persisted
    end

    it "accepts several entries of the wallet without an external id" do
      existing = create(:catalog_wallet_transaction, external_id: nil)

      expect(create(:catalog_wallet_transaction, catalog_wallet: existing.catalog_wallet, external_id: nil)).to be_persisted
    end
  end

  describe "#finalizes_before_payment?" do
    subject(:transaction) { build(:catalog_wallet_transaction, :pending, invoice_requires_successful_payment:) }

    let(:invoice_requires_successful_payment) { false }

    it { is_expected.to be_finalizes_before_payment }

    context "when the entry has no payment to wait for" do
      let(:invoice_requires_successful_payment) { nil }

      it { is_expected.not_to be_finalizes_before_payment }
    end

    context "when the invoice must be paid first" do
      let(:invoice_requires_successful_payment) { true }

      it { is_expected.not_to be_finalizes_before_payment }
    end
  end

  describe "#automatic_paid?" do
    it "returns true for an ongoing-balance entry bought for a price" do
      expect(build(:catalog_wallet_transaction, :ongoing_balance)).to be_automatic_paid
    end

    it "returns false for a free ongoing-balance entry" do
      expect(build(:catalog_wallet_transaction, :ongoing_balance, purchase_amount_cents: 0)).not_to be_automatic_paid
    end

    it "returns false for a paid explicit top-up" do
      expect(build(:catalog_wallet_transaction, purchase_amount_cents: 4_200)).not_to be_automatic_paid
    end

    it "returns false for a paid billing-cycle grant" do
      expect(build(:catalog_wallet_transaction, :billing_cycle_grant, purchase_amount_cents: 4_200)).not_to be_automatic_paid
    end
  end

  describe "#spending_priority" do
    it "returns the priority of an inbound entry" do
      expect(build(:catalog_wallet_transaction, priority: 10).spending_priority).to eq(10)
    end

    it "returns nil for an outbound entry" do
      expect(build(:catalog_wallet_transaction, :invoice_application).spending_priority).to be_nil
    end
  end
end
