# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::UpdateIssuingDateFromBillingEntityService do
  subject { described_class.new(invoice:, previous_issuing_date_settings:) }

  let(:invoice) do
    create(:invoice, :draft, customer:, issuing_date:, expected_finalization_date:, payment_due_date:, applied_grace_period: 12)
  end

  let(:customer) { create(:customer) }
  let(:issuing_date) { Time.current + old_grace_period.days }
  let(:expected_finalization_date) { Time.current + old_grace_period.days }
  let(:payment_due_date) { issuing_date }

  let(:previous_issuing_date_settings) do
    {
      subscription_invoice_issuing_date_anchor: "next_period_start",
      subscription_invoice_issuing_date_adjustment: "align_with_finalization_date",
      invoice_grace_period: old_grace_period
    }
  end

  let(:subscription_invoice_issuing_date_anchor) { "next_period_start" }
  let(:subscription_invoice_issuing_date_adjustment) { "align_with_finalization_date" }

  let(:old_grace_period) { 12 }
  let(:new_grace_period) { 1 }

  before do
    invoice.billing_entity.update!(
      subscription_invoice_issuing_date_anchor:,
      subscription_invoice_issuing_date_adjustment:,
      invoice_grace_period: new_grace_period
    )
  end

  shared_examples "does not change invoice dates" do
    it "does not change the issuing_date" do
      expect { subject.call }.not_to change { invoice.reload.issuing_date }
    end

    it "does not change the applied_grace_period" do
      expect { subject.call }.not_to change { invoice.reload.applied_grace_period }
    end

    it "does not change the payment due date" do
      expect { subject.call }.not_to change { invoice.reload.payment_due_date }
    end
  end

  context "when customer has invoice_grace_period" do
    before do
      invoice.customer.update!(invoice_grace_period: 12)
    end

    it_behaves_like "does not change invoice dates"
  end

  context "when invoice is not draft" do
    before do
      invoice.finalized!
    end

    it_behaves_like "does not change invoice dates"
  end

  context "when going from 12 to 15 days" do
    let(:new_grace_period) { 15 }

    it "changes the issuing_date by 3 days" do
      expect { subject.call }.to change(invoice, :issuing_date).by(3)
    end

    it "changes the expected_finalization_date by 3 days" do
      expect { subject.call }.to change(invoice, :expected_finalization_date).by(3)
    end

    it "changes the applied_grace_to 15" do
      expect { subject.call }.to change(invoice, :applied_grace_period).to(15)
    end

    it "changes the payment_due_date by 3 days" do
      expect { subject.call }.to change(invoice, :payment_due_date).by(3)
    end

    context "when the invoice uses another billing entity" do
      let(:invoice_billing_entity) { create(:billing_entity, organization: customer.organization) }
      let(:invoice) do
        create(
          :invoice,
          :draft,
          customer:,
          billing_entity: invoice_billing_entity,
          issuing_date:,
          expected_finalization_date:,
          payment_due_date:,
          applied_grace_period: 12
        )
      end

      it "uses the invoice billing entity grace period" do
        expect { subject.call }.to change(invoice, :applied_grace_period).to(15)
      end
    end
  end

  context "when going from 12 to 9 days" do
    let(:new_grace_period) { 9 }

    it "changes the issuing_date by 3 days" do
      expect { subject.call }.to change(invoice, :issuing_date).by(-3)
    end

    it "changes the expected_finalization_date by 3 days" do
      expect { subject.call }.to change(invoice, :expected_finalization_date).by(-3)
    end

    it "changes the applied_grace_to 9" do
      expect { subject.call }.to change(invoice, :applied_grace_period).to(9)
    end

    it "changes the payment_due_date by 3 days" do
      expect { subject.call }.to change(invoice, :payment_due_date).by(-3)
    end
  end

  context "when the invoice has a snapshotted payment term" do
    let(:invoice) do
      create(:invoice, :draft, customer:, issuing_date:, expected_finalization_date:, payment_due_date:, applied_grace_period: 12,
        payment_term: {term_type: "net", days: 5}, net_payment_term: 5)
    end

    let(:payment_due_date) { issuing_date + 5.days }
    let(:new_grace_period) { 15 }

    it "recomputes the due date from the snapshot and the new issuing date" do
      subject.call

      expect(invoice.payment_due_date).to eq(invoice.issuing_date + 5.days)
    end
  end

  context "when the invoice has a non-net snapshotted term" do
    let(:invoice) do
      create(:invoice, :draft, customer:, issuing_date:, expected_finalization_date:, payment_due_date:, applied_grace_period: 12,
        payment_term: {term_type: "end_of_month"}, net_payment_term: nil)
    end

    let(:payment_due_date) { issuing_date.end_of_month }
    let(:new_grace_period) { 15 }

    it "recomputes an end-of-month due date from the new issuing date" do
      subject.call

      expect(invoice.payment_due_date).to eq(invoice.issuing_date.to_date.end_of_month)
    end
  end

  context "when extending grace for a recurring contract draft with keep_anchor" do
    let(:subscription_invoice_issuing_date_adjustment) { "keep_anchor" }
    let(:previous_issuing_date_settings) { super().merge(subscription_invoice_issuing_date_adjustment:) }
    let(:new_grace_period) { 15 }
    let(:issuing_date) { Date.new(2026, 2, 1) }
    let(:expected_finalization_date) { issuing_date + old_grace_period }
    let(:invoice) do
      create(:invoice, :draft, customer:, invoice_type: :contract, created_at: Time.utc(2026, 2, 1),
        issuing_date:, expected_finalization_date:, payment_due_date:)
    end
    let(:organization) { customer.organization }
    let(:contract) { create(:contract, organization:, customer:) }
    let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:) }

    before do
      create(:billing_operation, organization:, customer:, contract_rate_card:, invoice:,
        reason: :periodic_continuation, billing_at: invoice.created_at)
    end

    it "moves the finalization date without moving the issue or due date" do
      described_class.call!(invoice:, previous_issuing_date_settings:)

      expect(invoice.reload).to have_attributes(
        issuing_date:, payment_due_date:, expected_finalization_date: issuing_date + new_grace_period
      )
    end

    it "cannot change an invoice finalized after the job loaded the draft" do
      Invoice.find(invoice.id).finalized!

      described_class.call!(invoice:, previous_issuing_date_settings:)

      expect(invoice.reload).to have_attributes(status: "finalized", issuing_date:, expected_finalization_date:)
    end

    context "when the draft already uses the new settings" do
      let(:previous_issuing_date_settings) { super().merge(subscription_invoice_issuing_date_adjustment: "align_with_finalization_date") }
      let(:expected_finalization_date) { issuing_date + new_grace_period }

      it "does not shift the dates when a queued update arrives late or is retried" do
        2.times do
          described_class.call!(invoice: invoice.reload, previous_issuing_date_settings:)

          expect(invoice.reload).to have_attributes(issuing_date:, payment_due_date:, expected_finalization_date:)
        end
      end
    end

    context "when processing and creation straddle midnight" do
      let(:subscription_invoice_issuing_date_anchor) { "current_period_end" }

      before do
        invoice.billing_operations.sole.update!(processed_at: Time.utc(2026, 1, 31, 23, 59), billing_at: Time.utc(2026, 1, 31))
      end

      it "projects the period end and grace from the processing day" do
        described_class.call!(invoice:, previous_issuing_date_settings:)

        expect(invoice.reload).to have_attributes(
          issuing_date: Date.new(2026, 1, 30), payment_due_date: Date.new(2026, 1, 30),
          expected_finalization_date: Date.new(2026, 2, 15) # Jan 31 + 15 days
        )
      end
    end
  end

  context "with issuing date preferences" do
    let(:recurring) { true }

    before do
      create(:invoice_subscription, invoice:, recurring:)
    end

    context "with current_period_end + keep_anchor" do
      let(:subscription_invoice_issuing_date_anchor) { "current_period_end" }
      let(:subscription_invoice_issuing_date_adjustment) { "keep_anchor" }
      let(:new_grace_period) { 2 }

      it "updates issuing_date and expected_finalization_date" do
        expect { subject.call }.to change(invoice, :issuing_date).by(-13)
          .and change(invoice, :expected_finalization_date).by(-10)
      end
    end

    context "with current_period_end + align_with_finalization_date" do
      let(:subscription_invoice_issuing_date_anchor) { "current_period_end" }
      let(:subscription_invoice_issuing_date_adjustment) { "align_with_finalization_date" }
      let(:new_grace_period) { 2 }

      it "updates issuing_date and expected_finalization_date" do
        expect { subject.call }.to change(invoice, :issuing_date).by(-10)
          .and change(invoice, :expected_finalization_date).by(-10)
      end
    end

    context "with next_period_start + keep_anchor" do
      let(:subscription_invoice_issuing_date_anchor) { "next_period_start" }
      let(:subscription_invoice_issuing_date_adjustment) { "keep_anchor" }
      let(:new_grace_period) { 2 }

      it "updates issuing_date and expected_finalization_date" do
        expect { subject.call }.to change(invoice, :issuing_date).by(-12)
          .and change(invoice, :expected_finalization_date).by(-10)
      end
    end

    context "with next_period_start + align_with_finalization_date" do
      let(:subscription_invoice_issuing_date_anchor) { "next_period_start" }
      let(:subscription_invoice_issuing_date_adjustment) { "align_with_finalization_date" }
      let(:new_grace_period) { 2 }

      it "updates issuing_date and expected_finalization_date" do
        expect { subject.call }.to change(invoice, :issuing_date).by(-10)
          .and change(invoice, :expected_finalization_date).by(-10)
      end
    end

    context "with preferences set on the customer level" do
      let(:customer) do
        create(
          :customer,
          subscription_invoice_issuing_date_anchor: "current_period_end",
          subscription_invoice_issuing_date_adjustment: "align_with_finalization_date",
          invoice_grace_period: 12
        )
      end

      let(:subscription_invoice_issuing_date_anchor) { "next_period_start" }
      let(:subscription_invoice_issuing_date_adjustment) { "keep_anchor" }
      let(:new_grace_period) { 2 }

      it "ignores billing_entity issuing date preferences" do
        expect { subject.call }.not_to change(invoice, :issuing_date)
      end

      it "ignores billing_entity inovice_grace_period" do
        expect { subject.call }.not_to change(invoice, :expected_finalization_date)
      end
    end

    context "when invoice is not recurring" do
      let(:recurring) { false }

      let(:subscription_invoice_issuing_date_anchor) { "current_period_end" }
      let(:subscription_invoice_issuing_date_adjustment) { "keep_anchor" }
      let(:new_grace_period) { 2 }

      it "ignores all issuing date preferences" do
        expect { subject.call }.to change(invoice, :issuing_date).by(-10)
      end

      it "applies new invoice_grace_period to expected_finalization_date" do
        expect { subject.call }.to change(invoice, :expected_finalization_date).by(-10)
      end
    end
  end
end
