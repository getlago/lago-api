# frozen_string_literal: true

require "rails_helper"

describe Clock::RetryFailedInvoicesJob, job: true do
  before_all do
    create_default(:organization)
  end

  subject { described_class }

  it_behaves_like "a unique job" do
    let(:job_args) { [] }
  end

  describe ".perform" do
    let_it_be(:customer) { create(:customer) }
    let_it_be(:failed_invoice) do
      create(
        :invoice,
        status: :failed,
        created_at: DateTime.parse("20 Jun 2022"),
        customer:,
        organization: customer.organization
      )
    end
    let(:error_detail) do
      create(
        :error_detail,
        owner: failed_invoice,
        organization: customer.organization,
        error_code: :tax_error,
        details: {
          tax_error: "validationError",
          tax_error_message: "You've exceeded your API limit of 10 per second"
        }
      )
    end

    let_it_be(:finalized_invoice) do
      create(
        :invoice,
        status: :finalized,
        created_at: DateTime.parse("20 Jun 2022"),
        customer:,
        organization: customer.organization
      )
    end

    before do
      failed_invoice
      finalized_invoice
      error_detail
      allow(Invoices::RetryService).to receive(:call)
    end

    context "with invalid product error" do
      let(:error_detail) do
        create(
          :error_detail,
          owner: failed_invoice,
          organization: customer.organization,
          error_code: :tax_error,
          details: {
            tax_error: "productExternalIdUnknown"
          }
        )
      end

      it "does not call the retry service" do
        current_date = DateTime.parse("22 Jun 2022")

        travel_to(current_date) do
          described_class.perform_now

          expect(Invoices::RetryService).not_to have_received(:call).with(invoice: failed_invoice)
          expect(Invoices::RetryService).not_to have_received(:call).with(invoice: finalized_invoice)
        end
      end
    end

    context "with api limit error" do
      let(:failed_purchase) do
        create(:invoice, :credit_purchase, status: :failed, tax_status: :failed, customer:, organization: customer.organization)
      end

      before do
        create(
          :error_detail,
          owner: failed_purchase,
          organization: customer.organization,
          error_code: :tax_error,
          details: {tax_error: "validationError", tax_error_message: "You've exceeded your API limit of 10 per second"}
        )
      end

      context "when the organization is deactivated" do
        include_context "with self-serve enabled"

        let(:paused_organization) { create(:organization, :deactivated) }
        let(:paused_invoice) do
          create(:invoice, status: :failed, organization: paused_organization, customer: create(:customer, organization: paused_organization))
        end

        before do
          create(:error_detail, owner: paused_invoice, organization: paused_organization, error_code: :tax_error,
            details: error_detail.details)
        end

        it "retries the invoices of the other organizations only" do
          described_class.perform_now

          expect(Invoices::RetryService).to have_received(:call).once.with(invoice: failed_invoice)
          expect(Invoices::RetryService).not_to have_received(:call).with(invoice: paused_invoice)
        end
      end

      it "calls the retry service, except for a failed credit purchase" do
        current_date = DateTime.parse("22 Jun 2022")

        travel_to(current_date) do
          described_class.perform_now

          expect(Invoices::RetryService).to have_received(:call).with(invoice: failed_invoice)
          expect(Invoices::RetryService).not_to have_received(:call).with(invoice: finalized_invoice)
          expect(Invoices::RetryService).not_to have_received(:call).with(invoice: failed_purchase)
        end
      end
    end
  end
end
