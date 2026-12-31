# frozen_string_literal: true

require "rails_helper"

RSpec.describe Payments::LoseDisputeService do
  subject(:lose_dispute_service) { described_class.new(payment:) }

  before_all do
    create_default(:organization)
    create_default(:customer)
  end

  describe "#call" do
    context "when payment does not exist" do
      let(:payment) { nil }

      it "returns a failure" do
        result = lose_dispute_service.call

        expect(result).to be_failure

        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("payment")
      end

      it "does not enqueue a send webhook job for the invoice" do
        expect { lose_dispute_service.call }.not_to have_enqueued_job(SendWebhookJob)
      end
    end

    context "when payable is not found" do
      let(:payment) { create(:payment, payable: create(:payment_request)) }

      before do
        payment.payable.destroy!
        payment.reload
      end

      it "marks all invoices as dispute lost" do
        result = lose_dispute_service.call

        expect(result).to be_failure

        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("payable")
      end
    end

    context "when payable is an invoice" do
      let(:payment) { create(:payment, payable: create(:invoice, status:)) }

      context "when the invoice is voided" do
        let(:status) { :voided }

        it "marks the dispute as lost" do
          result = lose_dispute_service.call

          expect(result).to be_success
          expect(result.invoices.sole.payment_dispute_lost_at).to be_present
        end

        it "enqueues a send webhook job for the invoice" do
          expect do
            lose_dispute_service.call
          end.to have_enqueued_job(SendWebhookJob).with("invoice.payment_dispute_lost", payment.payable, provider_error: nil)
        end

        it "enqueues a sync void invoice job" do
          expect do
            lose_dispute_service.call
          end.to have_enqueued_job(Invoices::ProviderTaxes::VoidJob).with(invoice: payment.payable)
        end
      end

      context "when the invoice is draft" do
        let(:status) { :draft }

        it "returns a failure" do
          result = lose_dispute_service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
          expect(result.error.code).to eq("not_disputable")
        end

        it "does not enqueue a send webhook job for the invoice" do
          expect { lose_dispute_service.call }.not_to have_enqueued_job(SendWebhookJob)
        end
      end

      context "when the invoice is finalized" do
        let(:status) { :finalized }

        it "marks the dispute as lost" do
          result = lose_dispute_service.call

          expect(result).to be_success
          expect(result.invoices.sole.payment_dispute_lost_at).to be_present
        end

        it "enqueues a send webhook job for the invoice" do
          expect do
            lose_dispute_service.call
          end.to have_enqueued_job(SendWebhookJob).with("invoice.payment_dispute_lost", payment.payable, provider_error: nil)
        end

        it "enqueues a sync void invoice job" do
          expect do
            lose_dispute_service.call
          end.to have_enqueued_job(Invoices::ProviderTaxes::VoidJob).with(invoice: payment.payable)
        end
      end

      context "when the dispute is already lost" do
        let(:payment) { create(:payment, payable: create(:invoice, status: :finalized, payment_dispute_lost_at:)) }
        let(:payment_dispute_lost_at) { 2.days.ago.change(usec: 0) }

        it "keeps the first loss" do
          result = lose_dispute_service.call

          expect(result).to be_success
          expect(result.invoices.sole.reload.payment_dispute_lost_at).to eq(payment_dispute_lost_at)
        end

        it "does not send the webhook or void the provider taxes again" do
          expect { lose_dispute_service.call }
            .to not_have_enqueued_job(SendWebhookJob)
            .and not_have_enqueued_job(Invoices::ProviderTaxes::VoidJob)
        end
      end
    end

    context "when payable is a payment request" do
      let(:payment_request) { create(:payment_request, invoices: create_list(:invoice, 3)) }
      let(:payment) { create(:payment, payable: payment_request) }

      it "marks all invoices as dispute lost" do
        result = lose_dispute_service.call

        expect(result).to be_success
        expect(result.invoices.count).to eq 3
        expect(result.invoices.pluck(:payment_dispute_lost_at)).to all be_within(5.seconds).of(Time.current)
        expect(SendWebhookJob).to have_been_enqueued.exactly(3).times.with("invoice.payment_dispute_lost", Invoice, provider_error: nil)
        expect(Invoices::ProviderTaxes::VoidJob).to have_been_enqueued.exactly(3).times
      end

      context "when one invoice is already lost" do
        let(:lost_invoice) { create(:invoice, payment_dispute_lost_at: 2.days.ago.change(usec: 0)) }
        let(:payment_request) { create(:payment_request, invoices: [lost_invoice, *create_list(:invoice, 2)]) }

        it "marks only the other invoices as lost and notifies for them only" do
          expect { lose_dispute_service.call }.not_to change { lost_invoice.reload.payment_dispute_lost_at }

          expect(SendWebhookJob).to have_been_enqueued.exactly(2).times.with("invoice.payment_dispute_lost", Invoice, provider_error: nil)
          expect(SendWebhookJob).not_to have_been_enqueued.with("invoice.payment_dispute_lost", lost_invoice, provider_error: nil)
          expect(Invoices::ProviderTaxes::VoidJob).to have_been_enqueued.exactly(2).times
          expect(Invoices::ProviderTaxes::VoidJob).not_to have_been_enqueued.with(invoice: lost_invoice)
        end
      end
    end
  end
end
