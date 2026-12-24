# frozen_string_literal: true

require "rails_helper"

RSpec.describe Organizations::TerminateBillingService do
  subject(:result) { described_class.call(organization:) }

  let(:organization) { create(:organization, feature_flags: ["product_catalog"]) }
  let(:customer) { create(:customer, organization:) }
  let(:plan) { create(:plan, organization:) }

  let(:active_subscription) { create(:subscription, customer:, plan:) }
  let(:pending_subscription) { create(:subscription, :pending, customer:, plan:) }
  let(:incomplete_subscription) { create(:subscription, :incomplete, customer:, plan:) }
  let(:activation_invoice) { create(:invoice, :open, customer:, organization:, invoice_type: :subscription) }
  let(:terminated_subscription) { create(:subscription, :terminated, customer:, plan:) }
  let(:active_contract) { create(:contract, customer:) }
  let(:draft_contract) { create(:contract, :draft, customer:) }
  let(:wallet) { create(:wallet, customer:) }

  let(:other_subscription) { create(:subscription) }
  let(:other_contract) { create(:contract) }
  let(:other_wallet) { create(:wallet) }

  before do
    allow(Utils::ActivityLog).to receive(:produce_after_commit)
    create(:subscription_activation_rule, subscription: incomplete_subscription, organization:, status: "pending")
    create(:invoice_subscription, invoice: activation_invoice, subscription: incomplete_subscription)
    [active_subscription, pending_subscription, incomplete_subscription, terminated_subscription, active_contract,
      draft_contract, wallet, other_subscription, other_contract, other_wallet].each(&:itself)
  end

  it "answers not found without an organization" do
    expect(described_class.call(organization: nil).error.error_code).to eq("organization_not_found")
  end

  it "terminates every live subscription, contract and wallet of the organization" do
    expect(result).to be_success

    expect(active_subscription.reload).to be_terminated
    expect(pending_subscription.reload).to be_canceled
    expect(incomplete_subscription.reload).to be_canceled
    expect(terminated_subscription.reload.terminated_at).to eq(terminated_subscription.terminated_at)
    expect(active_contract.reload).to be_terminated
    expect(draft_contract.reload).to be_canceled
    expect(wallet.reload).to be_terminated
  end

  it "bills the terminated subscriptions before it returns" do
    expect { result }.to change { active_subscription.invoices.count }.by(1)
  end

  context "when the organization is deactivated" do
    include_context "with self-serve enabled"

    let(:organization) { create(:organization, :deactivated, feature_flags: ["product_catalog"]) }

    it "terminates everything without a final invoice" do
      expect { result }.not_to change { organization.invoices.count }

      expect(result).to be_success
      expect(active_subscription.reload).to be_terminated
      expect(active_contract.reload).to be_terminated
      expect(wallet.reload).to be_terminated
    end

    context "with a plan paid in advance" do
      let(:plan) { create(:plan, :pay_in_advance, organization:, amount_cents: 31_00) }
      let(:active_subscription) do
        create(:subscription, customer:, plan:, started_at: Time.zone.parse("2026-03-05"), on_termination_credit_note: :refund)
      end

      before do
        invoice = create(:invoice, customer:, organization:, payment_status: :succeeded, total_amount_cents: 31_00,
          total_paid_amount_cents: 31_00, fees_amount_cents: 31_00)
        create(:fee, invoice:, subscription: active_subscription, fee_type: :subscription, amount_cents: 31_00)
      end

      it "creates no credit note" do
        travel_to(Time.zone.parse("2026-03-10")) do
          expect { result }.not_to change(CreditNote, :count)

          expect(active_subscription.reload).to be_terminated
        end
      end
    end
  end

  it "leaves other organizations alone" do
    result

    expect(other_subscription.reload).to be_active
    expect(other_contract.reload).to be_active
    expect(other_wallet.reload).to be_active
  end

  context "when a termination fails" do
    before do
      allow(Subscriptions::TerminateService).to receive(:call).and_wrap_original do |original, subscription:, **kwargs|
        if subscription == pending_subscription
          BaseResult.new.single_validation_failure!(field: :subscription, error_code: "cannot_terminate")
        else
          original.call(subscription:, **kwargs)
        end
      end
    end

    it "terminates the others, then fails with its error" do
      expect(result.error.messages).to eq(subscription: ["cannot_terminate"])

      expect(pending_subscription.reload).to be_pending
      expect(active_subscription.reload).to be_terminated
      expect(active_contract.reload).to be_terminated
      expect(wallet.reload).to be_terminated
    end
  end

  context "when a termination raises" do
    before do
      allow(Subscriptions::TerminateService).to receive(:call).and_wrap_original do |original, subscription:, **kwargs|
        raise ActiveRecord::StaleObjectError if subscription == active_subscription

        original.call(subscription:, **kwargs)
      end
    end

    it "terminates the others, then raises its error" do
      expect { result }.to raise_error(ActiveRecord::StaleObjectError)

      expect(active_subscription.reload).to be_active
      expect(pending_subscription.reload).to be_canceled
      expect(active_contract.reload).to be_terminated
      expect(wallet.reload).to be_terminated
    end
  end
end
