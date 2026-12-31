# frozen_string_literal: true

require "rails_helper"

RSpec.describe OrganizationDeletionRequest do
  subject(:deletion_request) { build(:organization_deletion_request) }

  describe "enums" do
    it do
      expect(deletion_request).to define_enum_for(:status)
        .backed_by_column_of_type(:enum)
        .validating
        .with_values(pending: "pending", purging: "purging", purged: "purged", failed: "failed")
    end
  end

  describe "associations" do
    it do
      expect(deletion_request).to belong_to(:organization).optional.inverse_of(:deletion_request)
      expect(deletion_request).to belong_to(:requested_by_user).class_name("User").optional
    end

    # The row is the record of the deletion: it has no foreign key, so it outlives the organization row.
    it "is saved without an organization row, as once the organization is purged" do
      deletion_request = create(:organization_deletion_request, organization_id: SecureRandom.uuid, status: :purged)

      expect(deletion_request.reload.organization).to be_nil
    end
  end

  describe "validations" do
    it do
      expect(deletion_request).to validate_presence_of(:purge_at)
      expect(deletion_request).to validate_presence_of(:reason)
      expect(deletion_request).to validate_numericality_of(:attempts).only_integer.is_greater_than_or_equal_to(0)
    end
  end

  describe "#hold_reason" do
    let(:organization) { create(:organization, :with_sandbox) }
    let(:deletion_request) { build(:organization_deletion_request, organization_id: organization.id) }

    shared_context "with paused billing" do
      before do
        allow(Lago::SelfServe).to receive(:enabled?).and_return(true)
        organization.update!(activation_status: :deactivated, deactivated_at: Time.current, deactivation_reason: :fraud)
      end
    end

    context "when nothing holds the purge" do
      before do
        create(:invoice, organization:, status: :finalized)
        create(:payment, organization:, payable_payment_status: :succeeded)
      end

      it { expect(deletion_request.hold_reason).to be_nil }
    end

    context "with a draft invoice, deleted with the rest" do
      before { create(:invoice, organization:, status: :draft) }

      it { expect(deletion_request.hold_reason).to be_nil }
    end

    context "with a failed invoice, deleted with the rest" do
      before { create(:invoice, organization:, status: :failed, tax_status: :failed) }

      it { expect(deletion_request.hold_reason).to be_nil }
    end

    context "with terminated subscriptions and wallets" do
      let(:customer) { create(:customer, organization:) }

      before do
        create(:subscription, :terminated, organization:, customer:)
        create(:wallet, :terminated, organization:, customer:)
      end

      it { expect(deletion_request.hold_reason).to be_nil }
    end

    context "with a subscription not terminated yet" do
      before { create(:subscription, organization:, customer: create(:customer, organization:)) }

      it { expect(deletion_request.hold_reason).to eq("billing_live") }
    end

    context "with a contract of the sandbox not terminated yet" do
      let(:sandbox) { organization.sandbox_organization }

      before { create(:contract, organization: sandbox, customer: create(:customer, organization: sandbox)) }

      it { expect(deletion_request.hold_reason).to eq("billing_live") }
    end

    context "with a wallet not terminated yet" do
      before { create(:wallet, organization:, customer: create(:customer, organization:)) }

      it { expect(deletion_request.hold_reason).to eq("billing_live") }
    end

    context "with a terminated contract" do
      let(:customer) { create(:customer, organization:) }
      let(:contract) { create(:contract, :terminated, organization:, customer:, started_at: 1.month.ago) }
      let(:next_billing_at) { nil }
      let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:, next_billing_at: 1.day.from_now) }

      before do
        create(:rate_card_rate, organization:, rate_card: contract_rate_card.rate_card)
        contract_rate_card.update!(next_billing_at:)
      end

      it "is nil once its final coverage is billed" do
        expect(deletion_request.hold_reason).to be_nil
      end

      context "when its final coverage is not scheduled yet" do
        let(:next_billing_at) { 1.minute.ago }

        it "names the contract billing" do
          expect(deletion_request.hold_reason).to eq("contract_billing_due")
        end

        context "when the billing is paused" do
          include_context "with paused billing"

          it "is nil, as no clock bills it" do
            expect(deletion_request.hold_reason).to be_nil
          end
        end
      end

      context "when a scheduled units change is not reconciled yet" do
        before do
          create(:contract_rate_card_term, organization:, contract_rate_card:, application_timing: :next_billing_cycle,
            effective_date: 1.day.ago.to_date, reconcile_at: 1.minute.ago, units: 10)
        end

        it "names the contract billing" do
          expect(deletion_request.hold_reason).to eq("contract_billing_due")
        end

        it "is nil on a canceled contract, as no clock reconciles it" do
          contract.update!(status: :canceled, terminated_at: nil, canceled_at: Time.current)

          expect(deletion_request.hold_reason).to be_nil
        end

        context "when the billing is paused" do
          include_context "with paused billing"

          it "is nil, as no clock reconciles it" do
            expect(deletion_request.hold_reason).to be_nil
          end
        end
      end

      context "when its final operation is not processed yet" do
        before { create(:billing_operation, organization:, customer:, contract_rate_card:, billing_at: 1.minute.ago) }

        it "names the contract billing" do
          expect(deletion_request.hold_reason).to eq("contract_billing_due")
        end

        context "when the billing is paused" do
          include_context "with paused billing"

          it "is nil, as no clock processes it" do
            expect(deletion_request.hold_reason).to be_nil
          end
        end
      end
    end

    context "with an invoice waiting for its taxes" do
      before { create(:invoice, organization:, status: :pending) }

      it "names the invoice" do
        expect(deletion_request.hold_reason).to eq("invoice_pending")
      end

      context "when the billing is paused" do
        include_context "with paused billing"

        it "is nil, as no clock finalizes it" do
          expect(deletion_request.hold_reason).to be_nil
        end
      end
    end

    context "with an invoice of the sandbox still generating" do
      before { create(:invoice, organization: organization.sandbox_organization, status: :generating) }

      it { expect(deletion_request.hold_reason).to eq("invoice_generating") }
    end

    context "with a payment still processing" do
      before { create(:payment, organization:, payable_payment_status: :processing) }

      it { expect(deletion_request.hold_reason).to eq("payment_pending") }
    end

    context "with a refund not sent to the payment provider yet" do
      let(:customer) { create(:customer, organization:) }
      let(:invoice) { create(:invoice, organization:, customer:, payment_status:, payment_dispute_lost_at:) }
      let(:payment_status) { :succeeded }
      let(:payment_dispute_lost_at) { nil }
      let(:payment_provider) { create(:stripe_provider, organization:) }
      let(:payment_attributes) { {payment_provider:} }
      let(:created_at) { Time.current }
      let(:credit_note) do
        create(:credit_note, organization:, customer:, invoice:, refund_status: :pending, refund_amount_cents: 120,
          credit_amount_cents: 0, balance_amount_cents: 0, created_at:)
      end

      before do
        create(:payment, organization:, customer:, payable: invoice, payable_payment_status: :succeeded, **payment_attributes)
        credit_note
      end

      it "names the refund" do
        expect(deletion_request.hold_reason).to eq("refund_pending")
      end

      context "when CS Admin waived it" do
        before { deletion_request.refund_hold_waived_at = Time.current }

        it { expect(deletion_request.hold_reason).to be_nil }

        it "is still held by what comes after the refund" do
          create(:payment, organization:, payable_payment_status: :processing)

          expect(deletion_request.hold_reason).to eq("payment_pending")
        end
      end

      context "when it has reached the provider" do
        before { create(:refund, organization:, credit_note:, payment: invoice.payments.sole, payment_provider:) }

        it { expect(deletion_request.hold_reason).to be_nil }
      end

      context "when it has failed" do
        before { credit_note.update!(refund_status: :failed) }

        it { expect(deletion_request.hold_reason).to be_nil }
      end

      context "when the payment is manual, as no job sends it" do
        let(:payment_attributes) do
          {payment_provider: nil, payment_provider_customer: nil, payment_type: :manual, reference: "transfer", amount_cents: invoice.total_due_amount_cents}
        end

        it { expect(deletion_request.hold_reason).to be_nil }
      end

      context "when the provider has no refund job" do
        let(:payment_provider) { create(:cashfree_provider, organization:) }

        it { expect(deletion_request.hold_reason).to be_nil }
      end

      context "when the invoice is not fully paid, as no job is enqueued" do
        let(:payment_status) { :pending }

        it { expect(deletion_request.hold_reason).to be_nil }
      end

      context "when the payment dispute is lost, as the job skips it" do
        let(:payment_dispute_lost_at) { 1.day.ago }

        it { expect(deletion_request.hold_reason).to be_nil }
      end

      context "when it was created long before the request, as its job is gone" do
        let(:created_at) { 2.days.ago }

        it { expect(deletion_request.hold_reason).to be_nil }
      end
    end

    context "with an invoice of another organization" do
      before { create(:invoice, organization: create(:organization), status: :generating) }

      it { expect(deletion_request.hold_reason).to be_nil }
    end
  end

  describe "#hold_limit_passed?" do
    it "leaves more time to a payment than to the other reasons" do
      deletion_request.purge_at = 7.days.ago
      expect(deletion_request.hold_limit_passed?("refund_pending")).to be(true)
      expect(deletion_request.hold_limit_passed?("payment_pending")).to be(false)

      deletion_request.purge_at = 30.days.ago
      expect(deletion_request.hold_limit_passed?("payment_pending")).to be(true)
    end
  end
end
