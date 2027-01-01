# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillingOperation do
  subject(:operation) { build(:billing_operation, organization:, customer:, contract_rate_card:) }

  let(:organization) { create(:organization) }
  let(:customer) { contract_customer }
  let(:contract_customer) { create(:customer, organization:) }
  let(:contract) { create(:contract, organization: card_organization, customer: contract_customer) }
  let(:card_organization) { organization }
  let(:contract_rate_card) { create(:contract_rate_card, organization: card_organization, contract:) }

  describe "enums" do
    it do
      expect(operation).to define_enum_for(:reason)
        .backed_by_column_of_type(:enum)
        .validating
        .with_values(described_class::REASONS)
      expect(operation).to define_enum_for(:cancellation_reason)
        .backed_by_column_of_type(:enum)
        .validating(allowing_nil: true)
        .with_values(described_class::CANCELLATION_REASONS)
        .with_prefix
    end
  end

  describe "associations" do
    it do
      expect(operation).to belong_to(:organization)
      expect(operation).to belong_to(:customer)
      expect(operation).to belong_to(:contract_rate_card)
      expect(operation).to belong_to(:invoice).optional
      expect(operation).to have_many(:segments).class_name("BillingOperationSegment").inverse_of(:billing_operation).order(:position)
      expect(operation).to have_many(:reconciliations).class_name("BillingOperation")
        .with_foreign_key(:contract_rate_card_id).with_primary_key(:contract_rate_card_id).inverse_of(false)
    end

    describe "#reconciliations" do
      let(:cycle_start) { Time.utc(2026, 9, 1) }
      let(:renewal) do
        create(:billing_operation, organization:, customer:, contract_rate_card:,
          action_type: "renew_fixed_advance", target_cycle_started_at: cycle_start)
      end

      it "groups reconciliations by card and cycle, including work waiting for the clock" do
        pending = create(:billing_operation, organization:, customer:, contract_rate_card:,
          action_type: "reconcile_advance_coverage", target_cycle_started_at: cycle_start)
        completed = create(:billing_operation, organization:, customer:, contract_rate_card:,
          action_type: "reconcile_advance_coverage", target_cycle_started_at: cycle_start,
          billing_at: pending.billing_at + 1.hour, processed_at: Time.current)
        create(:billing_operation, organization:, customer:, contract_rate_card:,
          action_type: "reconcile_advance_coverage", target_cycle_started_at: cycle_start + 1.month, billing_at: pending.billing_at + 2.hours)
        create(:billing_operation, action_type: "reconcile_advance_coverage", target_cycle_started_at: cycle_start)
        renewal

        expect(renewal.reconciliations).to eq([pending, completed])
      end
    end
  end

  describe "Scopes" do
    describe ".processable" do
      it "selects periodic operations and units changes and skips rate-change reconciliations" do
        periodic = described_class::PERIODIC_ACTIONS.keys.map do |action_type|
          create(:billing_operation, organization:, customer:, contract_rate_card:, action_type:)
        end
        change = create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "reconcile_advance_coverage")
        create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "reconcile_advance_coverage", reason: :rate_change)

        expect(described_class.processable).to contain_exactly(*periodic, change)
      end
    end

    describe ".units_adjustments" do
      let(:change) { create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "reconcile_advance_coverage") }
      let(:replacement) do
        create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "reconcile_advance_coverage",
          reason: :contract_termination, billing_at: change.billing_at)
      end
      let(:final_close) { create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "close_fixed_arrears", reason: :contract_termination) }

      before do
        replacement
        final_close
      end

      it "keeps the original as the only units change and bills the replacement as an adjustment" do
        expect(described_class.units_changes).to eq([change])
        expect(described_class.units_adjustments).to contain_exactly(change, replacement)
        expect(described_class.advance_coverage).to contain_exactly(change, replacement)
        expect(replacement).to be_units_adjustment
        expect(replacement).not_to be_units_change
        expect(final_close).not_to be_units_adjustment
      end
    end

    describe ".reconciliation_sources" do
      subject(:sources) { contract_rate_card.billing_operations.reconciliation_sources(at:) }

      let(:at) { Time.utc(2026, 1, 15) }
      let(:pending) do
        create(:billing_operation, organization:, customer:, contract_rate_card:, created_at: at - 1.day, billing_at: at - 3.days)
      end
      let(:completed_at_edit) do
        create(:billing_operation, organization:, customer:, contract_rate_card:, created_at: at,
          processed_at: at, billing_at: at - 2.days)
      end
      let(:completed_after_edit) do
        create(:billing_operation, organization:, customer:, contract_rate_card:, created_at: at - 1.day,
          processed_at: at + 1.hour, billing_at: at - 1.day)
      end

      before do
        pending
        completed_at_edit
        completed_after_edit
        create(:billing_operation, organization:, customer:, contract_rate_card:, created_at: at - 1.day, processed_at: at - 1.second)
        create(:billing_operation, organization:, customer:, contract_rate_card:, created_at: at + 1.second)
        create(:billing_operation, organization:, customer:, contract_rate_card:, created_at: at - 1.day, reason: :late_payment)
        create(:billing_operation, organization:, customer:, contract_rate_card:, created_at: at - 1.day,
          cancelled_at: at, cancellation_reason: :rate_change)
        create(:billing_operation, organization:, customer:, contract_rate_card:, created_at: at - 1.day,
          action_type: "renew_recurring_metered_advance")
        create(:billing_operation, organization:, customer:, contract_rate_card:, created_at: at - 1.day,
          action_type: "reconcile_advance_coverage")
        create(:billing_operation, created_at: at - 1.day)
      end

      it "returns only this card's eligible fixed advance snapshots in billing order" do
        expect(sources).to eq([pending, completed_at_edit, completed_after_edit])
      end
    end

    describe ".pending" do
      let(:pending_operation) { create(:billing_operation) }
      let(:cancelled_operation) do
        create(
          :billing_operation,
          cancelled_at: Time.current,
          cancellation_reason: :contract_termination
        )
      end

      before do
        pending_operation
        create(:billing_operation, processed_at: Time.current)
        cancelled_operation
      end

      it "excludes processed and cancelled operations" do
        expect(described_class.pending).to eq([pending_operation])
      end

      it "persists cancellation without marking the operation processed" do
        expect(cancelled_operation.reload.cancellation_reason).to eq("contract_termination")
        expect(cancelled_operation.processed_at).to be_nil
      end
    end

    describe ".due_for_processing" do
      let(:timestamp) { Time.utc(2026, 2, 1) }
      let(:past_operation) { create(:billing_operation, billing_at: timestamp - 1.second) }
      let(:due_operation) { create(:billing_operation, billing_at: timestamp) }
      let(:future_operation) { create(:billing_operation, billing_at: timestamp + 1.second) }
      let(:completed_operation) { create(:billing_operation, billing_at: timestamp - 2.seconds, processed_at: timestamp - 1.second) }
      let(:cancelled_operation) do
        create(:billing_operation, billing_at: timestamp - 3.seconds, cancelled_at: timestamp - 1.second,
          cancellation_reason: :contract_termination)
      end

      before do
        past_operation
        due_operation
        future_operation
        completed_operation
        cancelled_operation
      end

      it "keeps pending operations due inclusively and orders by billing date" do
        expect(described_class.due_for_processing(timestamp).order(:billing_at, :id))
          .to eq([past_operation, due_operation])
      end
    end

    describe ".earliest_per_contract_rate_card" do
      let(:other_contract) { create(:contract, organization:, customer:) }
      let(:other_card) { create(:contract_rate_card, organization:, contract: other_contract) }
      let(:first_created_at) { Time.utc(2026, 1, 1, 9) }
      let(:billing_at) { Time.utc(2026, 2, 1) }
      let(:same_day_winner) do
        create(:billing_operation, organization:, customer:, contract_rate_card:, billing_at:, created_at: first_created_at,
          action_type: "close_fixed_arrears", id: "00000000-0000-4000-8000-000000000001")
      end
      let(:same_day_loser) do
        create(:billing_operation, organization:, customer:, contract_rate_card:, billing_at:, created_at: first_created_at,
          action_type: "close_fixed_arrears", id: "00000000-0000-4000-8000-000000000002")
      end
      let(:later_operation) do
        create(:billing_operation, organization:, customer:, contract_rate_card:, billing_at: billing_at + 1.day,
          action_type: "close_fixed_arrears", created_at: first_created_at - 1.day)
      end
      let(:other_card_operation) do
        create(:billing_operation, organization:, customer:, contract_rate_card: other_card,
          action_type: "close_fixed_arrears", billing_at: billing_at - 1.day)
      end

      before do
        same_day_winner
        same_day_loser
        later_operation
        other_card_operation
      end

      it "selects the earliest pending row per card using billing, creation, and id order" do
        selected = described_class.earliest_per_contract_rate_card.index_by(&:contract_rate_card_id)

        expect(selected).to eq({
          contract_rate_card.id => same_day_winner,
          other_card.id => other_card_operation
        })
      end

      context "when an earlier ineligible row exists" do
        let(:earlier_reconciliation) do
          create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "reconcile_advance_coverage",
            reason: "rate_change", billing_at: billing_at - 1.day)
        end

        before { earlier_reconciliation }

        it "selects after caller filters have removed unsupported operations" do
          selected = described_class.due_for_processing(Time.utc(2026, 3, 1)).where(action_type: "close_fixed_arrears")
            .earliest_per_contract_rate_card.index_by(&:contract_rate_card_id)

          expect(selected.fetch(contract_rate_card.id)).to eq(same_day_winner)
        end
      end
    end

    describe ".to_cancel_on_termination" do
      subject(:operations) { card.billing_operations.to_cancel_on_termination(timestamp:, effective_end:, include_renewals: !card.discarded?) }

      let(:organization) { create(:organization) }
      let(:customer) { create(:customer, organization:) }
      let(:contract) { create(:contract, organization:, customer:) }
      let(:card) { create(:contract_rate_card, organization:, contract:, deleted_at:) }
      let(:deleted_at) { nil }
      let(:timestamp) { Time.utc(2026, 1, 15) }
      let(:effective_end) { timestamp }
      let(:started_at) { Time.utc(2026, 1, 1) }
      let(:ended_at) { Time.utc(2026, 2, 1) }
      let(:renewal) do
        create(:billing_operation, organization:, contract_rate_card: card, billing_at: timestamp,
          coverage_started_at: started_at, coverage_ended_at: ended_at)
      end
      let(:future) do
        create(:billing_operation, organization:, contract_rate_card: card, action_type: "close_fixed_arrears",
          billing_at: timestamp + 1.day, coverage_started_at: started_at, coverage_ended_at: ended_at)
      end
      let(:future_reconciliation) do
        create(:billing_operation, organization:, contract_rate_card: card, action_type: "reconcile_advance_coverage",
          reason: :rate_change, billing_at: timestamp + 1.day, coverage_started_at: started_at, coverage_ended_at: ended_at)
      end

      before do
        renewal
        future
        future_reconciliation
        create(:billing_operation, organization:, contract_rate_card: card, billing_at: started_at,
          coverage_started_at: started_at, coverage_ended_at: effective_end)
        create(:billing_operation, organization:, contract_rate_card: card, action_type: "close_fixed_arrears",
          billing_at: timestamp, coverage_started_at: started_at, coverage_ended_at: ended_at)
        create(:billing_operation, organization:, contract_rate_card: card, action_type: "reconcile_advance_coverage",
          billing_at: timestamp, coverage_started_at: started_at, coverage_ended_at: ended_at)
        create(:billing_operation, organization:, contract_rate_card: card, action_type: "regroup_paid_fees", reason: :late_payment,
          billing_at: timestamp + 1.second, coverage_started_at: started_at, coverage_ended_at: ended_at)
        create(:billing_operation, organization:, contract_rate_card: card, billing_at: timestamp + 1.day,
          processed_at: timestamp, coverage_started_at: started_at, coverage_ended_at: ended_at)
        create(:billing_operation, organization:, contract_rate_card: card, billing_at: timestamp + 1.day,
          cancelled_at: timestamp, cancellation_reason: :contract_termination,
          coverage_started_at: started_at, coverage_ended_at: ended_at)
        create(:billing_operation, billing_at: timestamp + 1.day)
      end

      it "selects future pending work except late payments, and due renewals extending beyond coverage end on this card only" do
        expect(operations).to match_array([future, future_reconciliation, renewal])
      end

      context "when the card is discarded" do
        let(:deleted_at) { timestamp }

        it "selects only future pending work" do
          expect(operations).to match_array([future, future_reconciliation])
        end
      end

      context "when the natural end precedes termination" do
        let(:effective_end) { Time.utc(2026, 1, 10) }

        it "uses the earlier coverage end" do
          expect(operations).to match_array([future, future_reconciliation, renewal])
        end
      end
    end

    describe ".units_changes" do
      let(:units_change) do
        create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "reconcile_advance_coverage")
      end

      before do
        units_change
        create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "reconcile_advance_coverage",
          reason: :rate_change)
        create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "close_fixed_arrears",
          reason: :contract_units_change)
      end

      it "returns only reconciliations recorded for a units change" do
        expect(described_class.units_changes).to eq([units_change])
      end
    end
  end

  describe "validations" do
    it do
      expect(operation).to validate_inclusion_of(:action_type).in_array(described_class::ACTION_TYPES.values)
      expect(operation).to validate_presence_of(:billing_at)
      expect(operation).to validate_presence_of(:target_cycle_started_at)
      expect(operation).to validate_presence_of(:coverage_started_at)
      expect(operation).to validate_presence_of(:coverage_ended_at)
      expect(operation).to validate_numericality_of(:cycle_duration_in_days).only_integer.is_greater_than(0).allow_nil
    end

    describe "coverage validation" do
      let(:operation) do
        build(:billing_operation, coverage_started_at: Time.utc(2026, 11, 1), coverage_ended_at: Time.utc(2026, 11, 1))
      end

      it "requires the exclusive end to follow the start" do
        expect(operation).not_to be_valid
        expect(operation.errors.where(:coverage_ended_at, :greater_than)).to be_present
      end
    end

    describe "units change validation" do
      let(:operation) do
        create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "reconcile_advance_coverage",
          units: 5)
      end
      let(:duplicate) do
        build(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "reconcile_advance_coverage",
          billing_at: operation.billing_at)
      end

      it "requires the quantity to be nonnegative numbers" do
        operation.units = -1

        expect(operation).not_to be_valid
        expect(operation.errors.attribute_names).to include(:units)
      end

      it "preserves the quantities and exact timestamp after the operation is saved" do
        timestamp = operation.billing_at

        expect(operation.update(units: 6, billing_at: timestamp + 1.second,
          action_type: "close_fixed_arrears", reason: "periodic_continuation")).to be(false)
        expect(operation.errors.attribute_names).to include(:units, :billing_at, :action_type, :reason)
        expect(operation.reload).to have_attributes(units: 5, billing_at: timestamp)
      end

      it "retains quantity history when billing completes without an invoice" do
        expect(operation.update(processed_at: Time.current)).to be(true)
        expect(operation.reload).to have_attributes(units: 5, invoice_id: nil)
      end

      it "allows a rate change on the same card at the same instant" do
        duplicate.reason = :rate_change
        expect { duplicate.save! }.to change(described_class, :count).by(1)
      end

      it "rejects another change for the same card and exact instant" do
        expect { duplicate.save! }.to raise_error(ActiveRecord::RecordNotUnique)
      end
    end

    describe "identity validation" do
      before { operation.valid? }

      it "accepts a customer and rate card from the same organization" do
        expect(operation.errors).to be_empty
      end

      context "when the customer differs from the contract customer" do
        let(:customer) { create(:customer, organization:) }

        it { expect(operation.errors.where(:customer, :invalid)).to be_present }
      end

      context "when the rate card belongs to another organization" do
        let(:card_organization) { create(:organization) }
        let(:contract_customer) { create(:customer, organization: card_organization) }

        it { expect(operation.errors.where(:organization, :invalid)).to be_present }
      end

      context "when the customer belongs to another organization" do
        let(:other_organization) { create(:organization) }
        let(:customer) { create(:customer, organization: other_organization) }

        it { expect(operation.errors.where(:organization, :invalid)).to be_present }
      end

      context "when an invoice is assigned" do
        let(:invoice) { create(:invoice, organization:, customer:) }
        let(:operation) { build(:billing_operation, organization:, customer:, contract_rate_card:, invoice:) }

        it "accepts an invoice for the same organization and customer" do
          expect(operation).to be_valid
        end

        context "when the invoice belongs to another customer in the same organization" do
          let(:other_customer) { create(:customer, organization:) }
          let(:invoice) { create(:invoice, organization:, customer: other_customer) }

          it do
            expect(operation).not_to be_valid
            expect(operation.errors.where(:invoice, :invalid)).to be_present
          end
        end

        context "when the invoice belongs to another organization" do
          let(:other_organization) { create(:organization) }
          let(:other_customer) { create(:customer, organization: other_organization) }
          let(:invoice) { create(:invoice, organization: other_organization, customer: other_customer) }

          it do
            expect(operation).not_to be_valid
            expect(operation.errors.where(:invoice, :invalid)).to be_present
          end
        end
      end

      context "when an assigned association id does not exist" do
        let(:missing_id) { SecureRandom.uuid }

        context "with a missing customer" do
          let(:customer) { nil }
          let(:operation) { build(:billing_operation, organization:, customer_id: missing_id, contract_rate_card:) }

          it do
            expect(operation).not_to be_valid
            expect(operation.errors.where(:customer, :invalid)).to be_present
          end
        end

        context "with a missing rate card" do
          let(:operation) { build(:billing_operation, organization:, customer:, contract_rate_card_id: missing_id) }

          it do
            expect(operation).not_to be_valid
            expect(operation.errors.where(:contract_rate_card, :invalid)).to be_present
          end
        end

        context "with a missing invoice" do
          let(:operation) { build(:billing_operation, organization:, customer:, contract_rate_card:, invoice_id: missing_id) }

          it do
            expect(operation).not_to be_valid
            expect(operation.errors.where(:invoice, :invalid)).to be_present
          end
        end
      end

      context "when an unsaved invoice is assigned" do
        let(:invoice) { build(:invoice, organization:, customer: other_customer) }
        let(:other_customer) { create(:customer, organization:) }
        let(:operation) { build(:billing_operation, organization:, customer:, contract_rate_card:, invoice:) }

        it { expect(operation.errors.where(:invoice, :invalid)).to be_present }
      end

      context "when reassigning identity associations" do
        let(:persisted_operation) { create(:billing_operation, organization:, customer:, contract_rate_card:).reload }
        let(:other_organization) { create(:organization) }
        let(:other_customer) { create(:customer, organization: other_organization) }
        let(:other_contract) { create(:contract, organization: other_organization, customer: other_customer) }
        let(:other_rate_card) { create(:contract_rate_card, organization: other_organization, contract: other_contract) }
        let(:other_invoice) { create(:invoice, organization: other_organization, customer: other_customer) }
        let(:unsaved_invoice) { build(:invoice, organization: other_organization, customer: other_customer) }

        it "revalidates when the invoice changes" do
          expect(persisted_operation.update(invoice: other_invoice)).to be(false)
          expect(persisted_operation.errors.where(:invoice, :invalid)).to be_present
        end

        it "validates an unsaved invoice before linking it" do
          expect(persisted_operation.update(invoice: unsaved_invoice)).to be(false)
          expect(persisted_operation.errors.where(:invoice, :invalid)).to be_present
        end

        it "revalidates when the organization changes" do
          expect(persisted_operation.update(organization: other_organization)).to be(false)
          expect(persisted_operation.errors.where(:organization, :invalid)).to be_present
        end

        it "revalidates when the customer changes" do
          expect(persisted_operation.update(customer: other_customer)).to be(false)
          expect(persisted_operation.errors.where(:organization, :invalid)).to be_present
        end

        it "revalidates when the rate card changes" do
          expect(persisted_operation.update(contract_rate_card: other_rate_card)).to be(false)
          expect(persisted_operation.errors.where(:organization, :invalid)).to be_present
        end
      end

      context "when updating state without changing identity" do
        let(:persisted_operation) { create(:billing_operation).reload }
        let(:queries) { [] }

        it "does not load identity associations" do
          persisted_operation

          ActiveSupport::Notifications.subscribed(
            ->(_name, _start, _finish, _id, payload) { queries << payload[:sql] if payload[:name] != "SCHEMA" },
            "sql.active_record"
          ) do
            persisted_operation.update!(processed_at: Time.current)
          end

          expect(queries.grep(/SELECT.*(organizations|customers|contract_rate_cards|contracts|invoices)/i)).to be_empty
        end
      end

      context "without a customer" do
        let(:customer) { nil }

        it { expect(operation.errors.where(:customer, :blank)).to be_present }
      end

      context "without a rate card" do
        let(:contract_rate_card) { nil }

        it { expect(operation.errors.where(:contract_rate_card, :blank)).to be_present }
      end

      context "without an organization" do
        let(:organization) { nil }
        let(:customer) { nil }
        let(:contract_customer) { nil }
        let(:contract_rate_card) { nil }

        it { expect(operation.errors.where(:organization, :blank)).to be_present }
      end
    end

    describe "cancellation state validation" do
      context "with a pending operation" do
        it { expect(operation).to be_valid }
      end

      context "with a completed operation" do
        let(:operation) { build(:billing_operation, processed_at: Time.current) }

        it { expect(operation).to be_valid }
      end

      context "with a cancelled operation" do
        let(:operation) { build(:billing_operation, cancelled_at: Time.current, cancellation_reason: :contract_termination) }

        it { expect(operation).to be_valid }
      end

      context "with a cancellation time but no cause" do
        let(:operation) { build(:billing_operation, cancelled_at: Time.current) }

        it do
          expect(operation).not_to be_valid
          expect(operation.errors.where(:cancelled_at, :invalid)).to be_present
        end
      end

      context "with a cause but no cancellation time" do
        let(:operation) { build(:billing_operation, cancellation_reason: :contract_termination) }

        it do
          expect(operation).not_to be_valid
          expect(operation.errors.where(:cancelled_at, :invalid)).to be_present
        end
      end

      context "with a cancelled and processed operation" do
        let(:operation) do
          build(:billing_operation, cancelled_at: Time.current, cancellation_reason: :contract_termination, processed_at: Time.current)
        end

        it do
          expect(operation).not_to be_valid
          expect(operation.errors.where(:processed_at, :invalid)).to be_present
        end
      end
    end
  end

  describe "#due_for_processing?" do
    subject(:due_for_processing) { operation.due_for_processing?(timestamp:) }

    let(:timestamp) { Time.utc(2026, 2, 1) }
    let(:billing_at) { timestamp }
    let(:processed_at) { nil }
    let(:cancelled_at) { nil }
    let(:operation) { described_class.new(billing_at:, processed_at:, cancelled_at:) }

    context "when billing is in the past" do
      let(:billing_at) { timestamp - 1.second }

      it { is_expected.to be(true) }
    end

    context "when billing is exactly due" do
      it { is_expected.to be(true) }
    end

    context "when billing is in the future" do
      let(:billing_at) { timestamp + 1.second }

      it { is_expected.to be(false) }
    end

    context "when already processed" do
      let(:processed_at) { timestamp }

      it { is_expected.to be(false) }
    end

    context "when cancelled" do
      let(:cancelled_at) { timestamp }

      it { is_expected.to be(false) }
    end
  end
end
