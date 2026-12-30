# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::UpdateService do
  subject(:invoice_service) do
    described_class.new(invoice:, params: update_args, webhook_notification:)
  end

  let(:invoice) { create(:invoice, payment_overdue: true) }
  let(:invoice_id) { invoice.id }
  let(:webhook_notification) { false }

  let(:update_args) do
    {
      payment_status: "succeeded",
      total_paid_amount_cents: 100
    }
  end

  let(:result) { invoice_service.call }

  describe "call" do
    it "updates the invoice" do
      expect(result).to be_success
      expect(result.invoice).to eq(invoice)
      expect(result.invoice).to have_attributes(
        payment_overdue: false,
        payment_status: update_args[:payment_status],
        total_paid_amount_cents: update_args[:total_paid_amount_cents]
      )
    end

    context "when the invoice settles with an open checkout session" do
      let(:payment_intent) { create(:payment_intent, invoice:) }

      before { payment_intent }

      it "expires the checkout session and enqueues a job to close it" do
        freeze_time do
          expect { result }.to have_enqueued_job_after_commit(PaymentIntents::ExpireJob).with(invoice, payment_intent)
          expect(payment_intent.reload).to have_attributes(status: "expired", expires_at: Time.current)
        end
      end

      context "when the paid amount does not change" do
        let(:invoice) { create(:invoice, payment_overdue: true, total_paid_amount_cents: 100) }

        it "expires the checkout session and enqueues a job to close it" do
          expect { result }.to have_enqueued_job_after_commit(PaymentIntents::ExpireJob).with(invoice, payment_intent)
          expect(payment_intent.reload).to be_expired
        end
      end

      context "when the invoice was already succeeded" do
        let(:invoice) { create(:invoice, payment_status: :succeeded, total_paid_amount_cents: 100) }

        it "does not enqueue the expire job" do
          expect { result }.not_to have_enqueued_job(PaymentIntents::ExpireJob)
          expect(payment_intent.reload).to be_active
        end
      end
    end

    context "when a payment fails with an open checkout session" do
      let(:invoice) { create(:invoice, total_amount_cents: 1000, total_paid_amount_cents: 0) }
      let(:payment_intent) { create(:payment_intent, invoice:) }
      let(:update_args) { {payment_status: "failed"} }

      before { payment_intent }

      it "keeps the checkout session, so the customer can try again" do
        expect { result }.not_to have_enqueued_job(PaymentIntents::ExpireJob)
        expect(invoice.reload).to be_payment_failed
        expect(payment_intent.reload).to be_active
      end
    end

    context "when a partial payment lowers the amount due with an open checkout session" do
      let(:invoice) { create(:invoice, total_amount_cents: 1000, total_paid_amount_cents: 0) }
      let(:payment_intent) { create(:payment_intent, invoice:) }
      let(:update_args) { {total_paid_amount_cents: 400} }

      before { payment_intent }

      it "expires the checkout session and enqueues a job to close it" do
        freeze_time do
          expect { result }.to have_enqueued_job_after_commit(PaymentIntents::ExpireJob).with(invoice, payment_intent)
          expect(payment_intent.reload).to have_attributes(status: "expired", expires_at: Time.current)
        end
      end

      context "when the paid amount does not change" do
        let(:invoice) { create(:invoice, total_amount_cents: 1000, total_paid_amount_cents: 400) }

        it "keeps the checkout session" do
          expect { result }.not_to have_enqueued_job(PaymentIntents::ExpireJob)
          expect(payment_intent.reload).to be_active
        end
      end

      context "when the paid amount is blank" do
        let(:update_args) { {total_paid_amount_cents: nil} }

        it "keeps the checkout session" do
          expect { result }.not_to have_enqueued_job(PaymentIntents::ExpireJob)
          expect(payment_intent.reload).to be_active
        end
      end

      context "when the payment settles the invoice" do
        let(:update_args) { {payment_status: "succeeded", total_paid_amount_cents: 1000} }

        it "expires the checkout session once and enqueues a job to close it" do
          expect { result }
            .to have_enqueued_job_after_commit(PaymentIntents::ExpireJob).with(invoice, payment_intent).exactly(:once)
          expect(payment_intent.reload).to be_expired
        end
      end

      context "when the invoice was already succeeded" do
        let(:invoice) { create(:invoice, payment_status: :succeeded, total_amount_cents: 1000, total_paid_amount_cents: 0) }

        it "expires the checkout session as the paid amount changed" do
          expect { result }.to have_enqueued_job_after_commit(PaymentIntents::ExpireJob).with(invoice, payment_intent)
          expect(payment_intent.reload).to be_expired
        end
      end
    end

    context "when the invoice settles without an open checkout session" do
      it "does not enqueue the expire job" do
        expect { result }.not_to have_enqueued_job(PaymentIntents::ExpireJob)
      end
    end

    context "when the invoice settles with a provider payment awaiting funds" do
      let(:payment) { create(:payment, :awaiting_bank_transfer, payable: invoice, payable_payment_status: :processing) }

      before { payment }

      it "enqueues a job to cancel the provider payment" do
        expect { result }.to have_enqueued_job_after_commit(PaymentProviders::CancelPaymentJob).with(payment)
      end

      context "when the payment is pending" do
        let(:payment) { create(:payment, payable: invoice, payable_payment_status: :pending) }

        it "enqueues a job to cancel the pending payment" do
          expect { result }.to have_enqueued_job_after_commit(PaymentProviders::CancelPaymentJob).with(payment)
        end
      end

      context "when the invoice was already succeeded" do
        let(:invoice) { create(:invoice, payment_status: :succeeded) }

        it "does not enqueue the cancel job" do
          expect { result }.not_to have_enqueued_job(PaymentProviders::CancelPaymentJob)
        end
      end

      context "when the payment status is not succeeded" do
        let(:update_args) { {payment_status: "failed"} }

        it "does not enqueue the cancel job" do
          expect { result }.not_to have_enqueued_job(PaymentProviders::CancelPaymentJob)
        end
      end
    end

    context "when the invoice settles through its own provider payment" do
      before { create(:payment, payable: invoice, status: "succeeded", payable_payment_status: :succeeded) }

      it "does not enqueue the cancel job" do
        expect { result }.not_to have_enqueued_job(PaymentProviders::CancelPaymentJob)
      end
    end

    context "when invoices is included in a payment request" do
      let(:customer) do
        create(
          :customer,
          last_dunning_campaign_attempt: 3,
          last_dunning_campaign_attempt_at: 1.day.ago
        )
      end

      let(:invoice) { create(:invoice, payment_overdue: true, customer:) }

      let(:payment_request) do
        create(:payment_request, customer:, invoices: [invoice])
      end

      before do
        payment_request
      end

      it "does not reset customer dunning campaign status counters" do
        expect { result && customer.reload }
          .to not_change(customer, :last_dunning_campaign_attempt)
          .and not_change { customer.last_dunning_campaign_attempt_at.to_i }
      end

      context "when payment request belongs to a dunning campaign" do
        let(:dunning_campaign) { create(:dunning_campaign) }
        let(:payment_request) do
          create(:payment_request, customer:, invoices: [invoice], dunning_campaign:)
        end

        it "resets customer dunning campaign status counters for the invoice currency" do
          expect { result && customer.reload }
            .to change(customer, :last_dunning_campaign_attempt).to(0)
            .and change(customer, :last_dunning_campaign_attempt_at).to(nil)
            .and change(customer, :dunning_currency_attempts).to({"EUR" => 0})
        end
      end
    end

    context "when updating payment status" do
      context "when invoice is in draft status" do
        let(:invoice) { create(:invoice, :draft) }

        it "does not update the invoice" do
          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
          expect(result.error.code).to eq("payment_status_update_on_draft_invoice")
        end
      end

      context "when invoice is not in draft status" do
        it "updates the invoice" do
          expect(result).to be_success
          expect(result.invoice).to eq(invoice)
          expect(result.invoice.payment_status).to eq(update_args[:payment_status])
        end
      end
    end

    context "with attached fees" do
      it "enqueues a job to update the payment_status of the fees" do
        expect { result }.to have_enqueued_job_after_commit(Invoices::UpdateFeesPaymentStatusJob).with(invoice)
      end
    end

    context "with metadata" do
      let(:invoice_metadata) { create(:invoice_metadata, invoice:) }
      let(:another_invoice_metadata) { create(:invoice_metadata, invoice:, key: "test", value: "1") }
      let(:update_args) do
        {
          metadata: [
            {
              id: invoice_metadata.id,
              key: "new key",
              value: "new value"
            },
            {
              key: "Added key",
              value: "Added value"
            }
          ]
        }
      end

      before do
        invoice_metadata
        another_invoice_metadata
      end

      it "updates metadata" do
        metadata_keys = result.invoice.metadata.pluck(:key)
        metadata_ids = result.invoice.metadata.pluck(:id)

        expect(result.invoice.metadata.count).to eq(2)
        expect(metadata_keys).to eq(["new key", "Added key"])
        expect(metadata_ids).to include(invoice_metadata.id)
        expect(metadata_ids).not_to include(another_invoice_metadata.id)
      end

      context "when invoice is in draft status" do
        let(:invoice) { create(:invoice, status: "draft") }

        it "fails to update metadata" do
          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
          expect(result.error.code).to eq("metadata_on_draft_invoice")
        end
      end

      context "when more than five metadata objects are provided" do
        let(:update_args) do
          {
            metadata: [
              {
                id: invoice_metadata.id,
                key: "new key",
                value: "new value"
              },
              {
                key: "Added key1",
                value: "Added value1"
              },
              {
                key: "Added key2",
                value: "Added value2"
              },
              {
                key: "Added key3",
                value: "Added value3"
              },
              {
                key: "Added key4",
                value: "Added value4"
              },
              {
                key: "Added key5",
                value: "Added value5"
              }
            ]
          }
        end

        it "fails to update invoice with metadata" do
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages.keys).to include(:metadata)
          expect(result.error.messages[:metadata]).to include("invalid_count")
        end
      end

      context "when the database refuses a key that a concurrent update has just added" do
        let(:invoice) { create(:invoice, payment_status: :pending, total_paid_amount_cents: 0) }
        let(:webhook_notification) { true }
        let(:update_args) do
          {
            payment_status: "succeeded",
            total_paid_amount_cents: 100,
            ready_for_payment_processing: false,
            metadata: [
              {id: invoice_metadata.id, key: invoice_metadata.key, value: invoice_metadata.value},
              {id: another_invoice_metadata.id, key: "test", value: "1"},
              {key: "test", value: "2"}
            ]
          }
        end

        before do
          # The concurrent request committed between the uniqueness check and the insert:
          # only the unique index can refuse the key.
          uniqueness_validator = Metadata::InvoiceMetadata.validators_on(:key)
            .find { it.is_a?(ActiveRecord::Validations::UniquenessValidator) }
          allow(uniqueness_validator).to receive(:validate_each)
        end

        it "answers value_already_exist on key and saves nothing" do
          expect { result }.not_to have_enqueued_job

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages).to eq(key: ["value_already_exist"])
          expect(invoice.reload).to have_attributes(
            payment_status: "pending",
            total_paid_amount_cents: 0,
            ready_for_payment_processing: true
          )
          expect(invoice.metadata.pluck(:key, :value))
            .to match_array([[invoice_metadata.key, invoice_metadata.value], ["test", "1"]])
        end
      end

      context "when another unique index refuses the update" do
        let(:other_invoice) do
          create(:invoice, organization: invoice.organization, customer: invoice.customer, x402_payment_token: "token")
        end

        before { invoice.x402_payment_token = other_invoice.x402_payment_token }

        it "raises the violation" do
          expect { result }.to raise_error(ActiveRecord::RecordNotUnique, /index_invoices_on_x402_payment_token/)
        end
      end
    end

    context "when invoice has hubspot integration" do
      let(:sync_invoices) { true }
      let(:organization) { create(:organization) }
      let(:customer) { create(:customer, organization:) }
      let(:integration) { create(:hubspot_integration, organization:, sync_invoices:) }
      let(:integration_customer) { create(:hubspot_customer, integration:, customer:, organization:) }
      let(:invoice) { create(:invoice, customer: integration_customer.customer, organization:) }

      it "enqueues a job to update the hubspot invoice" do
        expect { result }.to have_enqueued_job_after_commit(Integrations::Aggregator::Invoices::Hubspot::UpdateJob).with(invoice:)
      end

      context "when it should not sync hubspot invoices" do
        let(:sync_invoices) { false }

        it "does not enqueue a job to update the hubspot invoice" do
          result

          expect(Integrations::Aggregator::Invoices::Hubspot::UpdateJob).not_to have_been_enqueued
        end
      end
    end

    context "when invoice type is credit" do
      let(:subscription) { create(:subscription, customer: invoice.customer) }
      let(:wallet) { create(:wallet, customer: invoice.customer, balance: 10.0, credits_balance: 10.0) }
      let(:wallet_transaction) do
        create(:wallet_transaction, wallet:, amount: 15.0, credit_amount: 15.0, status: "pending")
      end
      let(:fee) do
        create(
          :fee,
          fee_type: "credit",
          invoiceable_type: "WalletTransaction",
          invoiceable_id: wallet_transaction.id,
          invoice:
        )
      end

      before do
        wallet_transaction
        fee
        subscription
        invoice.update(invoice_type: "credit")
      end

      context "when payment_status is succeeded" do
        let(:update_args) { {payment_status: "succeeded"} }

        it "calls Invoices::PrepaidCreditJob with the correct arguments" do
          expect { result }.to have_enqueued_job_after_commit(Invoices::PrepaidCreditJob).with(invoice, :succeeded)
        end
      end

      context "when payment_status is failed" do
        let(:update_args) { {payment_status: "failed"} }

        it "calls Invoices::PrepaidCreditJob with the correct arguments" do
          expect { result }.to have_enqueued_job_after_commit(Invoices::PrepaidCreditJob).with(invoice, :failed)
        end
      end
    end

    context "when invoice type is credit_purchase" do
      let(:invoice_status) { :open }
      let(:invoice) { create(:invoice, :credit_purchase, status: invoice_status, payment_overdue: false) }

      context "when payment_status is succeeded" do
        let(:update_args) { {payment_status: "succeeded"} }

        it "enqueues ResolveCreditPurchasePaymentJob" do
          expect { result }
            .to have_enqueued_job_after_commit(Invoices::ResolveCreditPurchasePaymentJob).with(invoice, :succeeded)
        end

        it "enqueues neither PrepaidCreditJob nor ResolveJob" do
          expect { result }
            .to not_have_enqueued_job(Invoices::PrepaidCreditJob)
            .and not_have_enqueued_job(Subscriptions::ActivationRules::Payment::ResolveJob)
        end
      end

      context "when payment_status is failed" do
        let(:update_args) { {payment_status: "failed"} }

        it "enqueues ResolveCreditPurchasePaymentJob" do
          expect { result }
            .to have_enqueued_job_after_commit(Invoices::ResolveCreditPurchasePaymentJob).with(invoice, :failed)
        end
      end

      context "when payment_status is pending" do
        let(:update_args) { {payment_status: "pending"} }

        it "does not enqueue ResolveCreditPurchasePaymentJob" do
          expect { result }.not_to have_enqueued_job(Invoices::ResolveCreditPurchasePaymentJob)
        end
      end

      context "when the purchase is closed" do
        let(:invoice_status) { :closed }
        let(:update_args) { {payment_status: "succeeded"} }

        it "enqueues ResolveCreditPurchasePaymentJob" do
          expect { result }
            .to have_enqueued_job_after_commit(Invoices::ResolveCreditPurchasePaymentJob).with(invoice, :succeeded)
        end
      end

      context "when the purchase is finalized" do
        let(:invoice_status) { :finalized }
        let(:update_args) { {payment_status: "failed"} }

        it "preserves a refusal when a stale manual update repeats the failure" do
          described_class.call!(invoice: Invoice.find(invoice.id), params: update_args, provider_update: true, payment_refused: true)

          expect(result).to be_success
          expect(invoice.reload).to be_credit_purchase_payment_refused
        end

        it "does not replace a manual failure with a stale provider refusal" do
          described_class.call!(invoice: Invoice.find(invoice.id), params: update_args)

          described_class.call!(invoice:, params: update_args, provider_update: true, payment_refused: true)

          expect(invoice.reload).not_to be_credit_purchase_payment_refused
        end

        context "when another payment has already succeeded" do
          before { described_class.call!(invoice: Invoice.find(invoice.id), params: {payment_status: :succeeded}) }

          it "ignores a provider refusal" do
            expect do
              described_class.call!(invoice:, params: update_args, provider_update: true, payment_refused: true)
            end.not_to have_enqueued_job(Invoices::ResolveCreditPurchasePaymentJob)
            expect(invoice.reload).to be_payment_succeeded
            expect(invoice).not_to be_credit_purchase_payment_refused
          end

          it "ignores a pending provider update" do
            expect do
              described_class.call!(invoice:, params: {payment_status: :pending}, provider_update: true)
            end.not_to have_enqueued_job
            expect(invoice.reload).to be_payment_succeeded
          end

          it "still accepts a manual payment status change" do
            expect { result }.to have_enqueued_job(Invoices::ResolveCreditPurchasePaymentJob).with(invoice, :failed)
            expect(invoice.reload).to be_payment_failed
            expect(invoice).not_to be_credit_purchase_payment_refused
          end

          it "still records the amount paid by a successful provider update" do
            described_class.call!(invoice:, params: {payment_status: :succeeded, total_paid_amount_cents: 100}, provider_update: true)

            expect(invoice.reload.total_paid_amount_cents).to eq(100)
          end
        end

        it "enqueues ResolveCreditPurchasePaymentJob" do
          expect { result }
            .to have_enqueued_job_after_commit(Invoices::ResolveCreditPurchasePaymentJob).with(invoice, :failed)
        end

        it "keeps the invoice finalized with a failed payment" do
          result

          expect(invoice.reload).to have_attributes(status: "finalized", payment_status: "failed")
        end

        context "when payment_status is succeeded" do
          let(:update_args) { {payment_status: "succeeded"} }

          it "enqueues ResolveCreditPurchasePaymentJob" do
            expect { result }
              .to have_enqueued_job_after_commit(Invoices::ResolveCreditPurchasePaymentJob).with(invoice, :succeeded)
          end
        end
      end

      context "when the purchase failed on its taxes" do
        let(:invoice_status) { :failed }

        %w[succeeded failed].each do |payment_status|
          context "when payment_status is #{payment_status}" do
            let(:update_args) { {payment_status:} }

            it "refuses the update" do
              expect { result }
                .to not_change { invoice.reload.payment_status }.from("pending")
                .and not_have_enqueued_job(Invoices::ResolveCreditPurchasePaymentJob)

              expect(result).not_to be_success
              expect(result.error).to be_a(BaseService::ForbiddenFailure)
              expect(result.error.code).to eq("payment_status_update_on_failed_invoice")
            end
          end
        end

        context "when payment_status does not change" do
          let(:update_args) { {payment_status: "pending"} }

          it "accepts it" do
            expect(result).to be_success
          end
        end
      end

      context "when the purchase is voided" do
        let(:invoice_status) { :voided }

        %w[succeeded failed].each do |payment_status|
          context "when payment_status is #{payment_status}" do
            let(:update_args) { {payment_status:} }

            it "does not enqueue ResolveCreditPurchasePaymentJob" do
              expect { result }.not_to have_enqueued_job(Invoices::ResolveCreditPurchasePaymentJob)
            end
          end
        end
      end
    end

    context "when a failed subscription invoice is marked as paid" do
      let(:invoice) { create(:invoice, :subscription, status: :failed, payment_overdue: false) }

      it "updates it as before" do
        expect(result).to be_success
        expect(invoice.reload.payment_status).to eq("succeeded")
      end
    end

    context "when a subscription invoice payment fails" do
      let(:invoice) { create(:invoice, status: :open, invoice_type: :subscription, payment_overdue: false) }
      let(:update_args) { {payment_status: "failed"} }

      it "does not enqueue ResolveCreditPurchasePaymentJob" do
        expect { result }.not_to have_enqueued_job(Invoices::ResolveCreditPurchasePaymentJob)
      end
    end

    context "when invoice is subscription_gated and payment_status changes" do
      let(:subscription) do
        create(:subscription, :incomplete, :with_activation_rules,
          organization: invoice.organization, customer: invoice.customer, plan:,
          activation_rules_config: [{type: "payment", timeout_hours: 48, status: "pending"}])
      end
      let(:plan) { create(:plan, organization: invoice.organization, pay_in_advance: true) }
      let(:invoice) { create(:invoice, status: :open, invoice_type: :subscription, payment_overdue: false) }

      before { create(:invoice_subscription, invoice:, subscription:) }

      context "when payment_status is succeeded" do
        let(:update_args) { {payment_status: "succeeded"} }

        it "enqueues ResolveJob" do
          expect { invoice_service.call }
            .to have_enqueued_job_after_commit(Subscriptions::ActivationRules::Payment::ResolveJob)
            .with(subscription, invoice, :succeeded)
        end
      end

      context "when payment_status is failed" do
        let(:update_args) { {payment_status: "failed"} }

        it "enqueues ResolveJob" do
          expect { invoice_service.call }
            .to have_enqueued_job_after_commit(Subscriptions::ActivationRules::Payment::ResolveJob)
            .with(subscription, invoice, :failed)
        end
      end
    end

    context "with payment_status update and notification is turned on" do
      let(:webhook_notification) { true }

      context "when invoice is visible" do
        it "delivers a webhook" do
          expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with("invoice.payment_status_updated", invoice)
        end

        it "produces an activity log" do
          result

          expect(Utils::ActivityLog).to have_produced("invoice.payment_status_updated").after_commit.with(invoice)
        end
      end

      context "when invoice is invisible" do
        before { invoice.update! status: :open }

        it "does not deliver a webhook" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)
        end
      end

      context "when payment status has not changed" do
        let(:invoice) { create(:invoice, payment_status: :succeeded) }

        it "does not deliver a webhook" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)
        end
      end
    end

    context "when invoice does not exist" do
      let(:invoice) { nil }

      it "returns an error" do
        expect(result).not_to be_success
        expect(result.error.error_code).to eq("invoice_not_found")
      end
    end

    context "when invoice payment_status is invalid" do
      let(:update_args) do
        {
          payment_status: "Foo Bar"
        }
      end

      it "returns an error" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages.keys).to include(:payment_status)
        expect(result.error.messages[:payment_status]).to include("value_is_invalid")
        expect(result.error.meta).to eq(payment_status: {allowed_values: %w[pending succeeded failed]})
      end
    end

    context "with validation error" do
      before do
        invoice.issuing_date = nil
        invoice.save(validate: false)
      end

      it "returns an error" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:issuing_date]).to eq(["value_is_mandatory"])
      end
    end
  end
end
