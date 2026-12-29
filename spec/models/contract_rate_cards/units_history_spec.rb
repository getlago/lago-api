# frozen_string_literal: true

require "rails_helper"

RSpec.describe ContractRateCards::UnitsHistory do
  subject(:history) { described_class.new(terms:, changes:, schedule:) }

  let(:customer) { build(:customer, timezone: "America/New_York") }
  let(:contract) { build(:contract, customer:) }
  let(:card) { build(:contract_rate_card, contract:) }
  let(:initial_term) { build(:contract_rate_card_term, contract_rate_card: card, effective_date: Date.new(2026, 9, 1), units: 8) }
  let(:scheduled_term) do
    build(:contract_rate_card_term, contract_rate_card: card, effective_date: Date.new(2026, 9, 10), units: 5, created_at: Time.utc(2026, 9, 10),
      application_timing: :next_billing_cycle)
  end
  let(:schedule) { instance_double(Billing::RateCards::Schedule, next_segment_start: Time.utc(2026, 10, 1, 4)) }
  let(:terms) { [initial_term, scheduled_term] }
  let(:changed_at) { Time.utc(2026, 9, 16, 12, 30, 0, 123456) }
  let(:changes) { [[changed_at, 10.to_d]] }

  it "uses the original quantity before the exact change and the new quantity from that instant" do
    expect(history.units_at(changed_at - Rational(1, 1_000_000))).to eq(8)
    expect(history.units_at(changed_at)).to eq(10)
    expect(history.units_by_timestamp).to be_frozen
  end

  it "preserves scheduled units at the next customer-local boundary" do
    expect(history.scheduled_term_at(changed_at)).to have_attributes(term: scheduled_term, starts_at: Time.utc(2026, 10, 1, 4))
    expect(history.units_at(Time.utc(2026, 10, 1, 4))).to eq(5)
    expect(history.scheduled_term_at(Time.utc(2026, 10, 1, 4))).to be_nil
  end

  context "with a long history of immediate changes" do
    let(:terms) { [] }
    let(:changes) { Array.new(1_000) { |i| [changed_at + i.seconds, i] } }

    it "includes the exact change instant without looking ahead" do
      expect(history.units_at(changed_at - 1.second)).to be_nil
      expect(history.units_at(changed_at)).to eq(0)
      expect(history.units_at(changed_at + 500.seconds - BillingSegment::MICROSECOND)).to eq(499)
      expect(history.units_at(changed_at + 500.seconds)).to eq(500)
      expect(history.units_at(changed_at + 1.day)).to eq(999)
    end
  end

  context "with two scheduled boundaries" do
    let(:later_term) { scheduled_term.dup.tap { it.effective_date = Date.new(2026, 10, 10) } }
    let(:terms) { [later_term, scheduled_term] }
    let(:first_boundary) { Time.utc(2026, 10, 1, 4) }
    let(:second_boundary) { Time.utc(2026, 11, 1, 4) }

    before do
      allow(schedule).to receive(:next_segment_start).with(after_date: later_term.effective_date).and_return(second_boundary)
    end

    it "returns only terms whose boundary is still ahead, in order" do
      expect(history.pending_terms_at(changed_at)).to eq([scheduled_term, later_term])
      expect(history.pending_terms_at(first_boundary)).to eq([later_term])
      expect(history.pending_terms_at(second_boundary)).to be_empty
    end
  end

  context "when an immediate change has the same instant as a dated term" do
    let(:changes) { [[Time.utc(2026, 10, 1, 4), 7.to_d]] }

    it "uses the immediate quantity once" do
      expect(history.units_at(Time.utc(2026, 10, 1, 4))).to eq(7)
      expect(history.units_by_timestamp.size).to eq(2)
    end
  end

  describe ".for" do
    subject(:result) { history.at(timestamp) }

    let(:history) { described_class.for(contract_rate_card) }

    let(:organization) { create(:organization) }
    let(:customer) { create(:customer, organization:, timezone: "America/New_York") }
    let(:contract) { create(:contract, organization:, customer:) }
    let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:, units: 8, effective_date: Date.new(2026, 9, 1), billing_anchor_date: Date.new(2026, 9, 1)) }
    let(:timestamp) { Time.utc(2026, 9, 15, 12, 30) }

    before do
      create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "reconcile_advance_coverage",
        billing_at: Time.utc(2026, 9, 15, 12, 30), units: 5)
      create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "reconcile_advance_coverage",
        billing_at: Time.utc(2026, 9, 15, 13), units: 10)
    end

    it "selects the change at its exact instant and excludes later changes" do
      expect(result.units).to eq(5)
    end

    context "when before the timestamped change" do
      let(:timestamp) { Time.utc(2026, 9, 15, 12, 29, 59) }

      it "uses the earlier quantity" do
        expect(result.units).to eq(8)
      end
    end

    context "when before the customer's local start day" do
      let(:timestamp) { Time.utc(2026, 9, 1, 3, 59, 59) }

      it "does not apply the legacy date in UTC" do
        expect(result.units).to be_nil
      end
    end

    context "with prepared history" do
      let(:history) { ContractRateCardUnitsHistoryQuery.call!(organization:, contract_rate_cards: [contract_rate_card]).histories.fetch(contract_rate_card.id) }

      before { history }

      it "uses the same ordering without another terms query" do
        queries = capture_sql { expect(result.units).to eq(5) }
        expect(queries.grep(/FROM "(?:contract_rate_cards_terms|billing_operations)"/i)).to be_empty
      end
    end

    context "with a scheduled units change" do
      let(:scheduled_at) { Time.utc(2026, 10, 1, 4) }
      let(:term_created_at) { Time.utc(2026, 9, 10) }

      before do
        create(:rate_card_rate, organization:, rate_card: contract_rate_card.rate_card, effective_from: Time.utc(2026, 9, 1))
        create(:contract_rate_card_term, organization:, contract_rate_card:, units: 12, effective_date: Date.new(2026, 9, 10), created_at: term_created_at, application_timing: :next_billing_cycle)
      end

      it "returns the scheduled quantity without applying it early" do
        expect(result.units).to eq(5)
        expect(result.scheduled_term).to have_attributes(units: 12, effective_date: Date.new(2026, 9, 10), starts_at: scheduled_at)
      end

      context "when the creation timestamp differs from the effective date" do
        let(:term_created_at) { Time.utc(2026, 10, 5) }

        it "resolves the scheduled boundary from the effective date" do
          expect(result.scheduled_term.starts_at).to eq(scheduled_at)
          expect(history.units_at(scheduled_at)).to eq(12)
        end
      end

      context "when the scheduled instant is reached" do
        let(:timestamp) { scheduled_at }

        it "returns the scheduled quantity as current and no future change" do
          expect(result.units).to eq(12)
          expect(result.scheduled_term).to be_nil
        end
      end

      context "with an immediate change at the scheduled boundary" do
        let(:timestamp) { scheduled_at }

        before do
          create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "reconcile_advance_coverage",
            billing_at: scheduled_at, units: 7)
        end

        it "applies the immediate change once at the exact instant" do
          expect(result.units).to eq(7)
          expect(history.units_by_timestamp.keys.count { it == scheduled_at }).to eq(1)
        end
      end
    end

    context "when reconciliation has already completed without an invoice" do
      before do
        contract_rate_card.billing_operations.find_by!(action_type: "reconcile_advance_coverage", billing_at: timestamp)
          .update!(processed_at: timestamp + 1.hour)
      end

      it "retains the original quantity change as history" do
        expect(result.units).to eq(5)
      end
    end

    context "when billing work is cancelled" do
      before do
        contract_rate_card.billing_operations.find_by!(action_type: "reconcile_advance_coverage", billing_at: timestamp)
          .update!(cancelled_at: timestamp + 1.hour, cancellation_reason: :rate_change)
      end

      it "retains the recorded units independently of the billing work" do
        expect(result.units).to eq(5)
      end
    end
  end
end
