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

    it "is nil when nothing holds the purge" do
      create(:invoice, organization:, status: :finalized)
      create(:payment, organization:, payable_payment_status: :succeeded)

      expect(deletion_request.hold_reason).to be_nil
    end

    it "is nil with a draft invoice, deleted with the rest" do
      create(:invoice, organization:, status: :draft)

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

        it "is nil when the billing is paused, as no clock bills it" do
          allow(Lago::SelfServe).to receive(:enabled?).and_return(true)
          organization.update!(activation_status: :deactivated, deactivated_at: Time.current, deactivation_reason: :fraud)

          expect(deletion_request.hold_reason).to be_nil
        end
      end

      context "when its final operation is not processed yet" do
        before { create(:billing_operation, organization:, customer:, contract_rate_card:, billing_at: 1.minute.ago) }

        it "names the contract billing" do
          expect(deletion_request.hold_reason).to eq("contract_billing_due")
        end
      end
    end

    it "names an invoice waiting for its taxes" do
      create(:invoice, organization:, status: :pending)

      expect(deletion_request.hold_reason).to eq("invoice_pending")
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
