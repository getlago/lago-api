# frozen_string_literal: true

require "rails_helper"

RSpec.describe CreditNotes::Refunds::GocardlessService do
  subject(:gocardless_service) { described_class.new(credit_note) }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:code) { "gocardless_1" }
  let_it_be(:customer) { create(:customer, payment_provider_code: code) }
  let_it_be(:invoice) { create(:invoice, organization:, customer:) }
  let(:gocardless_payment_provider) { create(:gocardless_provider, organization:, code:) }
  let(:payment) do
    create(
      :payment,
      payment_provider: gocardless_payment_provider,
      payment_provider_customer: gocardless_customer,
      amount_cents: 200,
      amount_currency: "CHF",
      payable_payment_status: "succeeded",
      payable: credit_note.invoice
    )
  end
  let(:credit_note) do
    create(
      :credit_note,
      customer:,
      invoice:,
      refund_amount_cents: 134,
      refund_amount_currency: "CHF",
      refund_status: :pending
    )
  end
  let(:gocardless_customer) { create(:gocardless_customer, customer:) }
  let(:gocardless_client) { instance_double(GoCardlessPro::Client) }
  let(:gocardless_refunds_service) { instance_double(GoCardlessPro::Services::RefundsService) }

  describe "#create" do
    before do
      payment

      allow(GoCardlessPro::Client).to receive(:new)
        .and_return(gocardless_client)
      allow(gocardless_client).to receive(:refunds)
        .and_return(gocardless_refunds_service)
      allow(gocardless_refunds_service).to receive(:create)
        .and_return(GoCardlessPro::Resources::Refund.new(
          "id" => "re_123456",
          "amount" => 134,
          "currency" => "chf",
          "status" => "paid"
        ))
    end

    it "creates a gocardless refund" do
      result = gocardless_service.create

      expect(result).to be_success

      expect(result.refund.id).to be_present

      expect(result.refund.credit_note).to eq(credit_note)
      expect(result.refund.refundable).to eq(credit_note)
      expect(result.refund.reason).to eq("credit_note")
      expect(result.refund.payment).to eq(payment)
      expect(result.refund.payment_provider).to eq(gocardless_payment_provider)
      expect(result.refund.payment_provider_customer).to eq(gocardless_customer)
      expect(result.refund.amount_cents).to eq(134)
      expect(result.refund.amount_currency).to eq("CHF")
      expect(result.refund.status).to eq("paid")
      expect(result.refund.provider_refund_id).to eq("re_123456")

      expect(result.credit_note).to be_succeeded
    end

    it "call SegmentTrackJob" do
      gocardless_service.create

      expect(SegmentTrackJob).to have_been_enqueued.with(
        membership_id: CurrentContext.membership,
        event: "refund_status_changed",
        properties: {
          organization_id: credit_note.organization.id,
          credit_note_id: credit_note.id,
          refund_status: "paid"
        }
      )
    end

    context "with a payment request for an invoice" do
      let(:payment_request) { create(:payment_request, :succeeded, customer:, invoices: [invoice]) }
      let(:payment) do
        create(
          :payment,
          payment_provider: gocardless_payment_provider,
          payment_provider_customer: gocardless_customer,
          amount_cents: 200,
          amount_currency: "CHF",
          payable_payment_status: "succeeded",
          payable: payment_request
        )
      end

      it "refunds the payment request payment" do
        result = gocardless_service.create

        expect(result).to be_success
        expect(result.refund.payment).to eq(payment)
        expect(gocardless_refunds_service).to have_received(:create)
          .with(hash_including(params: hash_including(links: {payment: payment.provider_payment_id})))
      end
    end

    context "with an error on gocardless" do
      before do
        allow(gocardless_refunds_service).to receive(:create)
          .and_raise(GoCardlessPro::Error.new("code" => "code", "message" => "error"))
      end

      it "delivers an error webhook" do
        expect { gocardless_service.create }
          .to raise_error(GoCardlessPro::Error)

        expect(SendWebhookJob).to have_been_enqueued
          .with(
            "credit_note.refund_failure",
            credit_note,
            provider_customer_id: gocardless_customer.provider_customer_id,
            provider_error: {
              message: "error",
              error_code: "code"
            }
          )
      end

      it "produces an activity log" do
        expect { gocardless_service.create }
          .to raise_error(GoCardlessPro::Error)

        expect(Utils::ActivityLog).to have_produced("credit_note.refund_failure").with(credit_note)
      end
    end

    context "with a validation error on gocardless" do
      before do
        allow(gocardless_refunds_service).to receive(:create)
          .and_raise(GoCardlessPro::ValidationError.new("code" => "code", "message" => "error"))
      end

      it "delivers an error webhook and returns an empty result" do
        expect(gocardless_service.create).to be_success

        expect(SendWebhookJob).to have_been_enqueued
          .with(
            "credit_note.refund_failure",
            credit_note,
            provider_customer_id: gocardless_customer.provider_customer_id,
            provider_error: {
              message: "error",
              error_code: "code"
            }
          )
      end
    end

    context "when credit note does not have a refund amount" do
      let(:credit_note) do
        create(
          :credit_note,
          customer:,
          refund_amount_cents: 0,
          refund_amount_currency: "CHF"
        )
      end

      it "does not create a refund" do
        result = gocardless_service.create

        expect(result).to be_success

        expect(result.credit_note).to eq(credit_note)
        expect(result.refund).to be_nil

        expect(gocardless_refunds_service).not_to have_received(:create)
      end
    end

    context "when invoice does not have a payment" do
      let(:payment) { nil }

      it "does not create a refund" do
        result = gocardless_service.create

        expect(result).to be_success

        expect(result.credit_note).to eq(credit_note)
        expect(result.refund).to be_nil

        expect(gocardless_refunds_service).not_to have_received(:create)
      end
    end

    context "when dispute was lost" do
      let(:invoice) { create(:invoice, :dispute_lost, customer:, organization:) }

      it "does not create a refund" do
        result = gocardless_service.create

        expect(result).to be_success

        expect(result.credit_note).to eq(credit_note)
        expect(result.refund).to be_nil

        expect(gocardless_refunds_service).not_to have_received(:create)
      end
    end

    context "when payment provider customer was discarded" do
      before { gocardless_customer.discard }

      it "creates a gocardless refund" do
        result = gocardless_service.create

        expect(result).to be_success

        expect(result.refund.id).to be_present

        expect(result.refund.credit_note).to eq(credit_note)
        expect(result.refund.payment).to eq(payment)
        expect(result.refund.payment_provider).to eq(gocardless_payment_provider)
        expect(result.refund.payment_provider_customer).to eq(gocardless_customer)
        expect(result.refund.amount_cents).to eq(134)
        expect(result.refund.amount_currency).to eq("CHF")
        expect(result.refund.status).to eq("paid")
        expect(result.refund.provider_refund_id).to eq("re_123456")

        expect(result.credit_note).to be_succeeded
      end
    end

    context "when the provider was disconnected and reconnected" do
      let(:reconnected_provider) { create(:gocardless_provider, organization:, code: "gocardless_reconnected") }
      let(:reconnected_customer) { create(:gocardless_customer, customer:, payment_provider: reconnected_provider) }

      before do
        gocardless_customer.discard!
        reconnected_customer
      end

      it "attaches the refund to the provider customer that holds the payment" do
        result = gocardless_service.create

        expect(result).to be_success
        expect(result.refund.payment_provider_customer_id).to eq(gocardless_customer.id)
      end
    end
  end

  describe "#update_status" do
    let(:refund) do
      create(:refund, credit_note:)
    end

    before do
      payment
      refund
      credit_note.pending!
    end

    it "updates the refund status" do
      result = gocardless_service.update_status(
        organization_id: organization.id,
        provider_refund_id: refund.provider_refund_id,
        status: "paid"
      )

      expect(result).to be_success

      expect(result.refund).to eq(refund)
      expect(result.refund.status).to eq("paid")

      expect(result.credit_note).to be_succeeded
    end

    it "calls SegmentTrackJob" do
      gocardless_service.update_status(
        organization_id: organization.id,
        provider_refund_id: refund.provider_refund_id,
        status: "paid"
      )

      expect(SegmentTrackJob).to have_been_enqueued.with(
        membership_id: CurrentContext.membership,
        event: "refund_status_changed",
        properties: {
          organization_id: credit_note.organization.id,
          credit_note_id: credit_note.id,
          refund_status: "paid"
        }
      )
    end

    context "when refund belongs to another organization" do
      it "does not update the refund nor the credit note" do
        result = gocardless_service.update_status(
          organization_id: create(:organization).id,
          provider_refund_id: refund.provider_refund_id,
          status: "succeeded"
        )

        expect(result).to be_success
        expect(result.refund).to be_nil
        expect(refund.reload.status).not_to eq("succeeded")
        expect(credit_note.reload).not_to be_succeeded
      end
    end

    context "when refund is not found" do
      it "returns an empty result" do
        result = gocardless_service.update_status(
          organization_id: organization.id,
          provider_refund_id: "foo",
          status: "paid"
        )

        expect(result).to be_success
        expect(result.refund).to be_nil
      end

      context "without metadata" do
        it "returns an empty result" do
          result = gocardless_service.update_status(
            organization_id: organization.id,
            provider_refund_id: "foo",
            status: "paid",
            metadata: nil
          )

          expect(result).to be_success
          expect(result.refund).to be_nil
        end
      end

      context "with a credit note id but no invoice id in metadata" do
        it "returns an empty result" do
          result = gocardless_service.update_status(
            organization_id: organization.id,
            provider_refund_id: "foo",
            status: "paid",
            metadata: {lago_credit_note_id: credit_note.id}
          )

          expect(result).to be_success
          expect(result.refund).to be_nil
        end
      end

      context "with invoice id in metadata" do
        subject(:result) do
          gocardless_service.update_status(
            organization_id: organization.id,
            provider_refund_id: "RF123456",
            status: "paid",
            metadata:
          )
        end

        let(:metadata) { {lago_invoice_id: invoice.id} }

        context "when invoice belongs to the organization but the refund was not created by lago" do
          it "returns an empty result and does not change the credit note" do
            expect(result).to be_success
            expect(result.refund).to be_nil
            expect(Refund.where(provider_refund_id: "RF123456")).to be_empty
            expect(credit_note.reload).to be_pending
          end
        end

        context "when the refund was created by lago" do
          let(:metadata) { {lago_invoice_id: invoice.id, lago_credit_note_id: credit_note.id} }

          context "with a credit note id" do
            it "returns a not found failure" do
              expect(result).not_to be_success
              expect(result.error).to be_a(BaseService::NotFoundFailure)
              expect(result.error.message).to eq("gocardless_refund_not_found")
            end
          end

          context "with a refund reason" do
            let(:metadata) { {lago_invoice_id: invoice.id, lago_refund_reason: "order_change"} }

            it "returns a not found failure" do
              expect(result).not_to be_success
              expect(result.error).to be_a(BaseService::NotFoundFailure)
              expect(result.error.message).to eq("gocardless_refund_not_found")
            end
          end

          context "when the invoice belongs to another organization" do
            let(:metadata) do
              {
                lago_invoice_id: create(:invoice, organization: create(:organization)).id,
                lago_credit_note_id: credit_note.id
              }
            end

            it "returns an empty result" do
              expect(result).to be_success
              expect(result.refund).to be_nil
            end
          end
        end
      end
    end

    context "when status is not valid" do
      it "fails" do
        result = gocardless_service.update_status(
          organization_id: organization.id,
          provider_refund_id: refund.provider_refund_id,
          status: "invalid"
        )

        expect(result).not_to be_success

        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:refund_status]).to include("value_is_invalid")
      end
    end

    context "when status is failed" do
      before do
        gocardless_service
      end

      it "delivers an error webhook" do
        result = gocardless_service.update_status(
          organization_id: organization.id,
          provider_refund_id: refund.provider_refund_id,
          status: "failed"
        )

        expect(result).not_to be_success

        expect(result.error).to be_a(BaseService::ServiceFailure)
        expect(result.error.code).to eq("refund_failed")
        expect(result.error.error_message).to eq("Refund failed to perform")

        expect(SendWebhookJob).to have_been_enqueued
          .with(
            "credit_note.refund_failure",
            credit_note,
            provider_customer_id: gocardless_customer.provider_customer_id,
            provider_error: {
              message: "Payment refund failed",
              error_code: nil
            }
          )
      end

      it "produces an activity log" do
        gocardless_service.update_status(
          organization_id: organization.id,
          provider_refund_id: refund.provider_refund_id,
          status: "failed"
        )

        expect(Utils::ActivityLog).to have_produced("credit_note.refund_failure").with(credit_note)
      end
    end
  end
end
