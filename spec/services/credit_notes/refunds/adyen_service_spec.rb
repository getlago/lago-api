# frozen_string_literal: true

require "rails_helper"

RSpec.describe CreditNotes::Refunds::AdyenService do
  subject(:adyen_service) { described_class.new(credit_note) }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:code) { "adyen_1" }
  let_it_be(:customer) { create(:customer, payment_provider_code: code) }
  let_it_be(:invoice) { create(:invoice, customer:, organization:) }
  let(:adyen_payment_provider) { create(:adyen_provider, organization:, code:) }
  let(:payment) do
    create(
      :payment,
      payment_provider: adyen_payment_provider,
      payment_provider_customer: adyen_customer,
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
  let(:adyen_customer) { create(:adyen_customer, customer:) }
  let(:adyen_client) { instance_double(Adyen::Client) }
  let(:modifications_api) { Adyen::ModificationsApi.new(adyen_client, 70) }
  let(:checkout) { Adyen::Checkout.new(adyen_client, 70) }
  let(:refunds_response) { generate(:adyen_refunds_response) }

  describe "#create" do
    before do
      payment

      allow(Adyen::Client).to receive(:new)
        .and_return(adyen_client)
      allow(adyen_client).to receive(:checkout)
        .and_return(checkout)
      allow(checkout).to receive(:modifications_api)
        .and_return(modifications_api)
      allow(modifications_api).to receive(:refund_captured_payment)
        .and_return(refunds_response)
    end

    it "creates a adyen refund and a refund" do
      result = adyen_service.create

      expect(result).to be_success

      expect(result.refund.id).to be_present

      expect(result.refund.credit_note).to eq(credit_note)
      expect(result.refund.refundable).to eq(credit_note)
      expect(result.refund.reason).to eq("credit_note")
      expect(result.refund.payment).to eq(payment)
      expect(result.refund.payment_provider).to eq(adyen_payment_provider)
      expect(result.refund.payment_provider_customer).to eq(adyen_customer)
      expect(result.refund.amount_cents).to eq(134)
      expect(result.refund.amount_currency).to eq("CHF")
      expect(result.refund.status).to eq("pending")
      expect(result.refund.provider_refund_id).to eq(refunds_response.response["pspReference"])

      expect(result.credit_note).not_to be_succeeded
      expect(result.credit_note.refunded_at).not_to be_present
    end

    it "call SegmentTrackJob" do
      adyen_service.create

      expect(SegmentTrackJob).to have_been_enqueued.with(
        membership_id: CurrentContext.membership,
        event: "refund_status_changed",
        properties: {
          organization_id: credit_note.organization.id,
          credit_note_id: credit_note.id,
          refund_status: "pending"
        }
      )
    end

    context "with a payment request for an invoice" do
      let(:payment_request) { create(:payment_request, :succeeded, customer:, invoices: [invoice]) }
      let(:payment) do
        create(
          :payment,
          payment_provider: adyen_payment_provider,
          payment_provider_customer: adyen_customer,
          amount_cents: 200,
          amount_currency: "CHF",
          payable_payment_status: "succeeded",
          payable: payment_request
        )
      end

      it "refunds the payment request payment" do
        result = adyen_service.create

        expect(result).to be_success
        expect(result.refund.payment).to eq(payment)
        expect(modifications_api).to have_received(:refund_captured_payment)
          .with(hash_including(paymentPspReference: payment.provider_payment_id), payment.provider_payment_id)
      end
    end

    context "with a currency whose Adyen minor units differ from Lago's" do
      let(:credit_note) do
        create(
          :credit_note,
          customer:,
          invoice:,
          total_amount_currency: "HUF",
          credit_amount_currency: "HUF",
          balance_amount_currency: "HUF",
          refund_amount_cents: 50_000,
          refund_amount_currency: "HUF",
          refund_status: :pending
        )
      end
      let(:refunds_response) do
        Adyen::AdyenResult.new(
          {
            "pspReference" => SecureRandom.uuid,
            "status" => "received",
            "amount" => {"currency" => "HUF", "value" => 5_000_000}
          }.to_json,
          {},
          200
        )
      end

      it "sends the amount in Adyen minor units and stores it in Lago minor units" do
        result = adyen_service.create

        expect(result).to be_success
        # Lago stores HUF with 0 decimals, Adyen expects 2: 50_000 * 10**2
        expect(modifications_api).to have_received(:refund_captured_payment)
          .with(hash_including(amount: {value: 5_000_000, currency: "HUF"}), payment.provider_payment_id)
        # Adyen answers 5_000_000 in its minor units: 5_000_000 / 10**2
        expect(result.refund.amount_cents).to eq(50_000)
        expect(result.refund.amount_currency).to eq("HUF")
      end
    end

    context "with a currency that has fewer Adyen minor units than Lago's" do
      let(:payment) do
        create(
          :payment,
          payment_provider: adyen_payment_provider,
          payment_provider_customer: adyen_customer,
          amount_cents: 2_000_000,
          amount_currency: "IDR",
          payable_payment_status: "succeeded",
          payable: credit_note.invoice
        )
      end
      let(:credit_note) do
        create(
          :credit_note,
          customer:,
          invoice:,
          total_amount_currency: "IDR",
          credit_amount_currency: "IDR",
          balance_amount_currency: "IDR",
          refund_amount_cents: 1_234_500,
          refund_amount_currency: "IDR",
          refund_status: :pending
        )
      end
      let(:refunds_response) do
        Adyen::AdyenResult.new(
          {
            "pspReference" => SecureRandom.uuid,
            "status" => "received",
            "amount" => {"currency" => "IDR", "value" => 12_345}
          }.to_json,
          {},
          200
        )
      end

      it "sends the amount in Adyen minor units and stores it in Lago minor units" do
        result = adyen_service.create

        expect(result).to be_success
        # Lago stores IDR with 2 decimals, Adyen expects 0: 1_234_500 / 10**2
        expect(modifications_api).to have_received(:refund_captured_payment)
          .with(hash_including(amount: {value: 12_345, currency: "IDR"}), payment.provider_payment_id)
        # Adyen answers 12_345 in its minor units: 12_345 * 10**2
        expect(result.refund.amount_cents).to eq(1_234_500)
        expect(result.refund.amount_currency).to eq("IDR")
      end

      context "with a fractional amount in Adyen minor units" do
        let(:credit_note) do
          create(
            :credit_note,
            customer:,
            invoice:,
            total_amount_currency: "IDR",
            credit_amount_currency: "IDR",
            balance_amount_currency: "IDR",
            refund_amount_cents: 1_234_550,
            refund_amount_currency: "IDR",
            refund_status: :pending
          )
        end
        let(:refunds_response) do
          Adyen::AdyenResult.new(
            {
              "pspReference" => SecureRandom.uuid,
              "status" => "received",
              "amount" => {"currency" => "IDR", "value" => 12_346}
            }.to_json,
            {},
            200
          )
        end

        it "rounds the amount half-up" do
          result = adyen_service.create

          expect(result).to be_success
          # 1_234_550 / 10**2 = 12_345.5, rounded half-up
          expect(modifications_api).to have_received(:refund_captured_payment)
            .with(hash_including(amount: {value: 12_346, currency: "IDR"}), payment.provider_payment_id)
          # Adyen answers 12_346 in its minor units: 12_346 * 10**2
          expect(result.refund.amount_cents).to eq(1_234_600)
        end
      end
    end

    context "with a currency whose Adyen minor units match Lago's" do
      let(:payment) do
        create(
          :payment,
          payment_provider: adyen_payment_provider,
          payment_provider_customer: adyen_customer,
          amount_cents: 20_000,
          amount_currency: "EUR",
          payable_payment_status: "succeeded",
          payable: credit_note.invoice
        )
      end
      let(:credit_note) do
        create(
          :credit_note,
          customer:,
          invoice:,
          total_amount_currency: "EUR",
          credit_amount_currency: "EUR",
          balance_amount_currency: "EUR",
          refund_amount_cents: 13_400,
          refund_amount_currency: "EUR",
          refund_status: :pending
        )
      end
      let(:refunds_response) do
        Adyen::AdyenResult.new(
          {
            "pspReference" => SecureRandom.uuid,
            "status" => "received",
            "amount" => {"currency" => "EUR", "value" => 13_400}
          }.to_json,
          {},
          200
        )
      end

      it "sends and stores the amount unchanged" do
        result = adyen_service.create

        expect(result).to be_success
        # EUR has 2 decimals in both Lago and Adyen: 13_400 unchanged
        expect(modifications_api).to have_received(:refund_captured_payment)
          .with(hash_including(amount: {value: 13_400, currency: "EUR"}), payment.provider_payment_id)
        # Adyen answers 13_400 in the same minor units: 13_400 unchanged
        expect(result.refund.amount_cents).to eq(13_400)
        expect(result.refund.amount_currency).to eq("EUR")
      end
    end

    context "with an error on adyen" do
      before do
        allow(modifications_api).to receive(:refund_captured_payment)
          .and_raise(Adyen::AdyenError.new(nil, nil, "error"))
      end

      it "delivers an error webhook" do
        expect { adyen_service.create }
          .to raise_error(Adyen::AdyenError)

        expect(SendWebhookJob).to have_been_enqueued
          .with(
            "credit_note.refund_failure",
            credit_note,
            provider_customer_id: adyen_customer.provider_customer_id,
            provider_error: {
              message: "error",
              error_code: nil
            }
          )
      end

      it "produces an activity log" do
        expect { adyen_service.create }
          .to raise_error(Adyen::AdyenError)

        expect(Utils::ActivityLog).to have_produced("credit_note.refund_failure").with(credit_note)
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
        result = adyen_service.create

        expect(result).to be_success

        expect(result.credit_note).to eq(credit_note)
        expect(result.refund).to be_nil

        expect(modifications_api).not_to have_received(:refund_captured_payment)
      end
    end

    context "when invoice does not have a payment" do
      let(:payment) { nil }

      it "does not create a refund" do
        result = adyen_service.create

        expect(result).to be_success

        expect(result.credit_note).to eq(credit_note)
        expect(result.refund).to be_nil

        expect(modifications_api).not_to have_received(:refund_captured_payment)
      end
    end

    context "when dispute was lost" do
      let(:invoice) { create(:invoice, :dispute_lost, customer:, organization:) }

      it "does not create a refund" do
        result = adyen_service.create

        expect(result).to be_success

        expect(result.credit_note).to eq(credit_note)
        expect(result.refund).to be_nil

        expect(modifications_api).not_to have_received(:refund_captured_payment)
      end
    end

    context "when payment provider customer was discarded" do
      before { adyen_customer.discard }

      it "creates a adyen refund and a refund" do
        result = adyen_service.create

        expect(result).to be_success

        expect(result.refund.id).to be_present

        expect(result.refund.credit_note).to eq(credit_note)
        expect(result.refund.payment).to eq(payment)
        expect(result.refund.payment_provider).to eq(adyen_payment_provider)
        expect(result.refund.payment_provider_customer).to eq(adyen_customer)
        expect(result.refund.amount_cents).to eq(134)
        expect(result.refund.amount_currency).to eq("CHF")
        expect(result.refund.status).to eq("pending")
        expect(result.refund.provider_refund_id).to eq(refunds_response.response["pspReference"])

        expect(result.credit_note).not_to be_succeeded
        expect(result.credit_note.refunded_at).not_to be_present
      end
    end

    context "when the provider was disconnected and reconnected" do
      let(:reconnected_provider) { create(:adyen_provider, organization:, code: "adyen_reconnected") }
      let(:reconnected_customer) { create(:adyen_customer, customer:, payment_provider: reconnected_provider) }

      before do
        adyen_customer.discard!
        reconnected_customer
      end

      it "attaches the refund to the provider customer that holds the payment" do
        result = adyen_service.create

        expect(result).to be_success
        expect(result.refund.payment_provider_customer_id).to eq(adyen_customer.id)
      end
    end
  end

  describe "#update_status" do
    let(:refund) do
      create(:refund, credit_note:)
    end

    before { credit_note.pending! }

    it "updates the refund status" do
      result = adyen_service.update_status(
        organization_id: organization.id,
        provider_refund_id: refund.provider_refund_id,
        status: "succeeded"
      )

      expect(result).to be_success

      expect(result.refund).to eq(refund)
      expect(result.refund.status).to eq("succeeded")

      expect(result.credit_note).to be_succeeded
    end

    it "calls SegmentTrackJob" do
      adyen_service.update_status(
        organization_id: organization.id,
        provider_refund_id: refund.provider_refund_id,
        status: "succeeded"
      )

      expect(SegmentTrackJob).to have_been_enqueued.with(
        membership_id: CurrentContext.membership,
        event: "refund_status_changed",
        properties: {
          organization_id: credit_note.organization.id,
          credit_note_id: credit_note.id,
          refund_status: "succeeded"
        }
      )
    end

    context "when refund belongs to another organization" do
      it "does not update the refund nor the credit note" do
        result = adyen_service.update_status(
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
      let(:refund) { nil }

      it "returns an empty result" do
        result = adyen_service.update_status(
          organization_id: organization.id,
          provider_refund_id: "foo",
          status: "succeeded"
        )

        expect(result).to be_success
        expect(result.refund).to be_nil
      end

      context "without metadata" do
        it "returns an empty result" do
          result = adyen_service.update_status(
            organization_id: organization.id,
            provider_refund_id: "foo",
            status: "succeeded",
            metadata: nil
          )

          expect(result).to be_success
          expect(result.refund).to be_nil
        end
      end

      context "with a credit note id but no invoice id in metadata" do
        it "returns an empty result" do
          result = adyen_service.update_status(
            organization_id: organization.id,
            provider_refund_id: "foo",
            status: "succeeded",
            metadata: {lago_credit_note_id: credit_note.id}
          )

          expect(result).to be_success
          expect(result.refund).to be_nil
        end
      end

      context "with invoice id in metadata" do
        it "returns an empty result" do
          result = adyen_service.update_status(
            organization_id: organization.id,
            provider_refund_id: "foo",
            status: "succeeded",
            metadata: {lago_invoice_id: SecureRandom.uuid}
          )

          expect(result).to be_success
          expect(result.refund).to be_nil
        end

        context "when invoice belongs to the organization but the refund was not created by lago" do
          it "returns an empty result and does not change the credit note" do
            result = adyen_service.update_status(
              organization_id: organization.id,
              provider_refund_id: "re_123456",
              status: "succeeded",
              metadata: {lago_invoice_id: invoice.id}
            )

            expect(result).to be_success
            expect(result.refund).to be_nil
            expect(Refund.where(provider_refund_id: "re_123456")).to be_empty
            expect(credit_note.reload).to be_pending
          end
        end

        context "when the refund was created by lago" do
          subject(:result) do
            adyen_service.update_status(
              organization_id: organization.id,
              provider_refund_id: "re_123456",
              status: "succeeded",
              metadata:
            )
          end

          let(:metadata) { {lago_invoice_id: invoice.id, lago_credit_note_id: credit_note.id} }

          context "with a credit note id" do
            it "returns a not found failure" do
              expect(result).not_to be_success
              expect(result.error).to be_a(BaseService::NotFoundFailure)
              expect(result.error.message).to eq("adyen_refund_not_found")
            end
          end

          context "with a refund reason" do
            let(:metadata) { {lago_invoice_id: invoice.id, lago_refund_reason: "order_change"} }

            it "returns a not found failure" do
              expect(result).not_to be_success
              expect(result.error).to be_a(BaseService::NotFoundFailure)
              expect(result.error.message).to eq("adyen_refund_not_found")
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
        result = adyen_service.update_status(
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
        payment
      end

      it "delivers an error webhook" do
        result = adyen_service.update_status(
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
            provider_customer_id: adyen_customer.provider_customer_id,
            provider_error: {
              message: "Payment refund failed",
              error_code: nil
            }
          )
      end

      it "produces an activity log" do
        adyen_service.update_status(
          organization_id: organization.id,
          provider_refund_id: refund.provider_refund_id,
          status: "failed"
        )

        expect(Utils::ActivityLog).to have_produced("credit_note.refund_failure").with(credit_note)
      end
    end
  end
end
