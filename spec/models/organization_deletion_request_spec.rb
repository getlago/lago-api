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

    it "is nil when nothing holds the purge" do
      create(:invoice, organization:, status: :finalized)
      create(:payment, organization:, payable_payment_status: :succeeded)

      expect(deletion_request.hold_reason).to be_nil
    end

    it "is nil with a draft invoice, deleted with the rest" do
      create(:invoice, organization:, status: :draft)

      expect(deletion_request.hold_reason).to be_nil
    end

    it "is nil once the subscriptions and wallets are terminated" do
      customer = create(:customer, organization:)
      create(:subscription, :terminated, organization:, customer:)
      create(:wallet, :terminated, organization:, customer:)

      expect(deletion_request.hold_reason).to be_nil
    end

    it "names a subscription not terminated yet" do
      create(:subscription, organization:, customer: create(:customer, organization:))

      expect(deletion_request.hold_reason).to eq("billing_live")
    end

    it "names a contract of the sandbox not terminated yet" do
      sandbox = organization.sandbox_organization
      create(:contract, organization: sandbox, customer: create(:customer, organization: sandbox))

      expect(deletion_request.hold_reason).to eq("billing_live")
    end

    it "names a wallet not terminated yet" do
      create(:wallet, organization:, customer: create(:customer, organization:))

      expect(deletion_request.hold_reason).to eq("billing_live")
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

    it "names an invoice of the sandbox still generating" do
      create(:invoice, organization: organization.sandbox_organization, status: :generating)

      expect(deletion_request.hold_reason).to eq("invoice_generating")
    end

    it "names a payment still processing" do
      create(:payment, organization:, payable_payment_status: :processing)

      expect(deletion_request.hold_reason).to eq("payment_pending")
    end

    it "ignores another organization" do
      create(:invoice, organization: create(:organization), status: :generating)

      expect(deletion_request.hold_reason).to be_nil
    end
  end
end
