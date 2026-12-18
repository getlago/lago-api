# frozen_string_literal: true

require "rails_helper"

describe Clock::FinalizeInvoicesJob, job: true do
  before_all do
    create_default(:organization)
  end

  subject { described_class }

  describe ".perform" do
    let_it_be(:customer) { create(:customer, invoice_grace_period: 3) }
    let_it_be(:draft_invoice) do
      create(
        :invoice,
        status: :draft,
        issuing_date: DateTime.parse("23 Jun 2022").to_date,
        expected_finalization_date: DateTime.parse("23 Jun 2022").to_date,
        customer:,
        organization: customer.organization
      )
    end
    let_it_be(:finalized_invoice) do
      create(
        :invoice,
        status: :finalized,
        issuing_date: DateTime.parse("23 Jun 2022").to_date,
        expected_finalization_date: DateTime.parse("23 Jun 2022").to_date,
        customer:,
        organization: customer.organization
      )
    end

    before do
      draft_invoice
      finalized_invoice
      allow(Invoices::RefreshDraftAndFinalizeService).to receive(:call)
    end

    context "when during the grace period" do
      it "does not call the finalize service" do
        current_date = DateTime.parse("22 Jun 2022")

        travel_to(current_date) do
          described_class.perform_now
          expect(Invoices::FinalizeJob).not_to have_been_enqueued.with(draft_invoice)
          expect(Invoices::FinalizeJob).not_to have_been_enqueued.with(finalized_invoice)
        end
      end
    end

    context "when after the grace period" do
      it "calls the finalize service" do
        current_date = DateTime.parse("24 Jun 2022")

        travel_to(current_date) do
          described_class.perform_now
          expect(Invoices::FinalizeJob).to have_been_enqueued.with(draft_invoice)
        end
      end
    end

    context "when the purge of a deletion has started" do
      let(:organization) { create(:organization, :with_sandbox, deletion_requested_at: 91.days.ago) }
      let(:sandbox_invoice) do
        create(:invoice, status: :draft, issuing_date: Date.new(2022, 6, 23), expected_finalization_date: Date.new(2022, 6, 23), organization: organization.sandbox_organization)
      end
      let(:production_invoice) do
        create(:invoice, status: :draft, issuing_date: Date.new(2022, 6, 23), expected_finalization_date: Date.new(2022, 6, 23), organization:)
      end
      let(:deletion_status) { :purging }

      before do
        create(:organization_deletion_request, organization_id: organization.id, status: deletion_status, purge_at: 1.day.ago)
        sandbox_invoice
        production_invoice
      end

      it "leaves the drafts of the organization and its sandbox, and finalizes the others" do
        travel_to(DateTime.parse("24 Jun 2022")) { described_class.perform_now }

        expect(Invoices::FinalizeJob).to have_been_enqueued.with(draft_invoice)
        expect(Invoices::FinalizeJob).not_to have_been_enqueued.with(sandbox_invoice)
        expect(Invoices::FinalizeJob).not_to have_been_enqueued.with(production_invoice)
      end

      context "when the deletion is still pending" do
        let(:deletion_status) { :pending }

        it "finalizes them" do
          travel_to(DateTime.parse("24 Jun 2022")) { described_class.perform_now }

          expect(Invoices::FinalizeJob).to have_been_enqueued.with(production_invoice)
          expect(Invoices::FinalizeJob).to have_been_enqueued.with(sandbox_invoice)
        end
      end
    end
  end
end
