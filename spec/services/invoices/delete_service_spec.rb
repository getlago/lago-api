# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::DeleteService do
  subject(:delete_service) { described_class.new(invoice:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:invoice) { create(:invoice, :draft, organization:, customer:) }

  describe "#call" do
    it "marks the invoice as deleted" do
      result = delete_service.call

      expect(result).to be_success
      expect(result.invoice).to be_deleted
      expect(invoice.reload).to be_deleted
    end

    it "enqueues the invoice.deleted webhook" do
      expect { delete_service.call }
        .to have_enqueued_job(SendWebhookJob).with("invoice.deleted", invoice)
    end

    it "produces an activity log" do
      described_class.call(invoice:)

      expect(Utils::ActivityLog).to have_produced("invoice.deleted").after_commit.with(invoice)
    end

    context "when the draft has a non-zero total and the customer has an active wallet" do
      let(:invoice) { create(:invoice, :draft, organization:, customer:, total_amount_cents: 850_00) }

      before { create(:wallet, organization:, customer:) }

      it "flags the customer wallets for refresh" do
        result = delete_service.call

        expect(result).to be_success
        expect(invoice.reload).to be_deleted
        expect(customer.reload.awaiting_wallet_refresh).to be(true)
      end
    end

    context "when the draft has a zero total and the customer has an active wallet" do
      let(:invoice) { create(:invoice, :draft, organization:, customer:, total_amount_cents: 0) }

      before { create(:wallet, organization:, customer:) }

      it "does not flag the customer wallets for refresh" do
        result = delete_service.call

        expect(result).to be_success
        expect(invoice.reload).to be_deleted
        expect(customer.reload.awaiting_wallet_refresh).to be(false)
      end
    end

    context "when the invoice bills a contract with a catalog wallet" do
      let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
      let(:invoice) { create(:invoice, :draft, organization:, customer:, total_amount_cents: 850_00) }
      let(:contract) { create(:contract, organization:, customer:) }
      let(:wallet_attributes) { {} }

      before do
        contract_rate_card = create(:contract_rate_card, organization:, contract:)
        rate_card_rate = create(:rate_card_rate, organization:, rate_card: contract_rate_card.rate_card)
        create(:product_fee, invoice:, contract:, contract_rate_card:, rate_card_rate:, organization:)
        create(:catalog_wallet, organization:, customer:, contract:, **wallet_attributes)
      end

      it "flags the contract for the clock without enqueueing a refresh" do
        expect { delete_service.call }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

        expect(invoice.reload).to be_deleted
        expect(contract.reload.awaiting_wallet_refresh).to be(true)
        expect(customer.reload.awaiting_wallet_refresh).to be(false)
      end

      context "when catalog wallets are disabled" do
        let(:organization) { create(:organization, feature_flags: %w[product_catalog]) }

        it "does not flag the contract" do
          expect { delete_service.call }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

          expect(invoice.reload).to be_deleted
          expect(contract.reload.awaiting_wallet_refresh).to be(false)
        end
      end

      context "when the contract only has a terminated wallet" do
        let(:wallet_attributes) { {terminated_at: Time.current} }

        it "does not flag the contract" do
          expect { delete_service.call }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

          expect(contract.reload.awaiting_wallet_refresh).to be(false)
        end
      end

      context "when the draft has a zero total" do
        let(:invoice) { create(:invoice, :draft, organization:, customer:, total_amount_cents: 0) }

        it "does not flag the contract" do
          expect { delete_service.call }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

          expect(invoice.reload).to be_deleted
          expect(contract.reload.awaiting_wallet_refresh).to be(false)
        end
      end
    end

    context "when invoice is nil" do
      let(:invoice) { nil }

      it "returns a not found failure" do
        result = delete_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("invoice")
      end
    end

    context "when invoice is not a draft" do
      let(:invoice) { create(:invoice, status: :finalized, organization:, customer:, total_amount_cents: 850_00) }

      before { create(:wallet, organization:, customer:) }

      it "returns a not allowed failure and does not delete the invoice" do
        result = delete_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
        expect(result.error.code).to eq("not_deletable")
        expect(invoice.reload).to be_finalized
        expect(customer.reload.awaiting_wallet_refresh).to be(false)
      end

      it "does not enqueue a webhook" do
        expect { delete_service.call }.not_to have_enqueued_job(SendWebhookJob)
      end
    end

    context "when the invoice has been synced externally" do
      let(:invoice) { create(:invoice, :draft, organization:, customer:, total_amount_cents: 850_00) }

      before do
        create(:wallet, organization:, customer:)
        create(:integration_resource, syncable: invoice)
      end

      it "returns a not allowed failure and does not delete the invoice" do
        result = delete_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
        expect(result.error.code).to eq("invoice_synced_to_external_system")
        expect(invoice.reload).to be_draft
        expect(customer.reload.awaiting_wallet_refresh).to be(false)
      end
    end

    context "when the draft invoice has a credit note" do
      let(:credit_note) { create(:credit_note, :draft, invoice:, customer:) }

      before { credit_note }

      it "marks the credit note as deleted alongside the invoice" do
        result = delete_service.call

        expect(result).to be_success
        expect(invoice.reload).to be_deleted
        expect(credit_note.reload).to be_deleted
      end
    end

    context "when the draft invoice has a credit note that cannot be deleted" do
      let(:invoice) { create(:invoice, :draft, organization:, customer:, total_amount_cents: 850_00) }
      let(:credit_note) { create(:credit_note, status: :finalized, invoice:, customer:) }

      before do
        create(:wallet, organization:, customer:)
        credit_note
      end

      it "returns a failure and does not delete the invoice or the credit note" do
        result = delete_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
        expect(result.error.code).to eq("credit_note_not_deletable")
        expect(invoice.reload).to be_draft
        expect(credit_note.reload).to be_finalized
        expect(customer.reload.awaiting_wallet_refresh).to be(false)
      end

      it "does not enqueue a webhook" do
        expect { delete_service.call }.not_to have_enqueued_job(SendWebhookJob)
      end
    end

    context "when the draft invoice has several credit notes and one cannot be deleted" do
      let(:deletable_credit_note) { create(:credit_note, :draft, invoice:, customer:, created_at: 2.days.ago) }
      let(:blocking_credit_note) { create(:credit_note, status: :finalized, invoice:, customer:, created_at: 1.day.ago) }
      let(:other_invoice) { create(:invoice, :draft, organization:, customer:) }

      before do
        deletable_credit_note
        blocking_credit_note
      end

      it "leaves every credit note and the invoice untouched" do
        result = delete_service.call

        expect(result).not_to be_success
        expect(invoice.reload).to be_draft
        expect(deletable_credit_note.reload).to be_draft
        expect(blocking_credit_note.reload).to be_finalized
      end

      it "does not enqueue a webhook" do
        expect { delete_service.call }.not_to have_enqueued_job(SendWebhookJob)
      end

      it "rolls back its own changes without affecting the surrounding transaction" do
        ActiveRecord::Base.transaction do
          other_invoice.update!(payment_overdue: true)
          delete_service.call
        end

        # the surrounding transaction's change is kept...
        expect(other_invoice.reload.payment_overdue).to be(true)
        # ...while the service's own cascade was rolled back
        expect(invoice.reload).to be_draft
        expect(deletable_credit_note.reload).to be_draft
      end
    end
  end
end
