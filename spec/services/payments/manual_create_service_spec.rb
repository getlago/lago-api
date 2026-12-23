# frozen_string_literal: true

require "rails_helper"

RSpec.describe Payments::ManualCreateService do
  describe "#call" do
    subject(:service) { described_class.new(organization:, params:) }

    let(:invoice) { create(:invoice, customer:, organization:, total_amount_cents: 10000, status: :finalized) }
    let(:params) { {invoice_id:, amount_cents:, reference: "ref1", paid_at:} }
    let(:paid_at) { 1.year.ago.iso8601 }
    let(:amount_cents) { 10000 }
    let(:invoice_id) { invoice.id }

    let_it_be(:organization, refind: true) { create_default(:organization) }

    before_all do
      create_default(:billing_entity)
    end

    let_it_be(:customer) { create(:customer, organization:) }

    context "when organization is not premium" do
      it "returns forbidden failure" do
        result = service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
      end

      context "when the invoice is an original advance_charges invoice" do
        let(:invoice) { create(:invoice, customer:, organization:, invoice_type: :advance_charges, total_amount_cents: 10000, status: :finalized) }

        it "records the payment" do
          result = service.call

          expect(result).to be_success
          expect(result.payment).to have_attributes(payable: invoice, amount_cents: 10000, payment_type: "manual")
        end
      end

      context "when the invoice is an advance_charges invoice regenerated from a voided one" do
        let(:voided_invoice) { create(:invoice, customer:, organization:, invoice_type: :advance_charges, status: :voided) }
        let(:invoice) do
          create(:invoice, customer:, organization:, invoice_type: :advance_charges, voided_invoice_id: voided_invoice.id, total_amount_cents: 10000, status: :finalized)
        end

        it "returns forbidden failure" do
          result = service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ForbiddenFailure)
        end
      end
    end

    context "when organization is premium", :premium do
      context "when invoice does not exist" do
        let(:invoice_id) { SecureRandom.uuid }

        it "returns not found failure" do
          result = service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::NotFoundFailure)
        end
      end

      context "when invoice is in status that does not allow manual payment" do
        let(:invoice) { create(:invoice, :draft, customer:, organization:) }

        it "returns forbidden failure" do
          result = service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ForbiddenFailure)
        end
      end

      context "when the invoice is an advance_charges invoice regenerated from a voided one" do
        let(:voided_invoice) { create(:invoice, customer:, organization:, invoice_type: :advance_charges, status: :voided) }
        let(:invoice) do
          create(:invoice, customer:, organization:, invoice_type: :advance_charges, voided_invoice_id: voided_invoice.id, total_amount_cents: 10000, status: :finalized)
        end

        it "records the payment" do
          result = service.call

          expect(result).to be_success
          expect(result.payment).to have_attributes(payable: invoice, amount_cents: 10000, payment_type: "manual")
        end
      end

      context "when a regenerated advance_charges invoice is voided" do
        let(:voided_invoice) { create(:invoice, customer:, organization:, invoice_type: :advance_charges, status: :voided) }
        let(:invoice) do
          create(:invoice, customer:, organization:, invoice_type: :advance_charges, voided_invoice_id: voided_invoice.id, total_amount_cents: 10000, status: :voided)
        end

        it "returns forbidden failure" do
          result = service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ForbiddenFailure)
        end
      end

      context "when invoice is a credit purchase" do
        let(:invoice) do
          create(:invoice, :credit_purchase, customer:, organization:, status: :finalized, total_amount_cents: 10000)
        end

        context "when the invoice is hidden until its payment" do
          let(:invoice) do
            create(:invoice, :credit_purchase, customer:, organization:, status: :open, total_amount_cents: 10000)
          end
          let(:wallet_transaction) do
            create(
              :catalog_wallet_transaction,
              :pending,
              organization:,
              catalog_wallet: create(:catalog_wallet, organization:, customer:),
              invoice:,
              invoice_requires_successful_payment: true,
              purchase_amount_cents: 10000,
              credit_amount_cents: 10000
            )
          end

          before { create(:credit_purchase_fee, organization:, invoice:, wallet_transaction:, amount_cents: 10000) }

          it "returns a not found failure without writing anything" do
            result = nil
            expect { result = service.call }
              .to not_change { invoice.reload.attributes }
              .and not_change { wallet_transaction.reload.attributes }

            expect(result).not_to be_success
            expect(result.error).to be_a(BaseService::NotFoundFailure)
            expect(result.error.error_code).to eq("invoice_not_found")
            expect(Payment.where(payable: invoice)).to be_empty
            expect(Invoices::ResolveCreditPurchasePaymentJob).not_to have_been_enqueued
          end
        end

        context "when the amount does not cover the whole invoice" do
          let(:amount_cents) { 4000 }

          it "returns a validation failure without writing anything" do
            result = nil
            expect { result = service.call }.not_to change { invoice.reload.attributes }

            expect(result).not_to be_success
            expect(result.error).to be_a(BaseService::ValidationFailure)
            expect(result.error.messages[:amount_cents]).to eq(["invalid_amount"])
            expect(Payment.where(payable: invoice)).to be_empty
          end
        end

        context "when the amount covers the whole invoice" do
          it "creates a payment" do
            result = service.call

            expect(result).to be_success
            expect(Payment.where(payable: invoice)).to eq([result.payment])
            expect(result.payment).to have_attributes(payment_type: "manual", amount_cents: 10000)
            expect(invoice.reload.payment_status).to eq("succeeded")
          end

          context "when the purchase has a pending entry" do
            let(:wallet) { create(:catalog_wallet, organization:, customer:) }
            let(:wallet_transaction) do
              create(
                :catalog_wallet_transaction,
                :pending,
                organization:,
                catalog_wallet: wallet,
                invoice:,
                invoice_requires_successful_payment: false,
                purchase_amount_cents: 10000,
                credit_amount_cents: 10000
              )
            end

            before { create(:credit_purchase_fee, organization:, invoice:, wallet_transaction:, amount_cents: 10000) }

            it "settles its entry" do
              service.call
              perform_enqueued_jobs(only: Invoices::ResolveCreditPurchasePaymentJob)

              expect(invoice.reload).to have_attributes(status: "finalized", payment_status: "succeeded")
              expect(wallet_transaction.reload).to be_settled
            end
          end
        end

        context "when the organization issues receipts" do
          let(:organization) { create(:organization, premium_integrations: %w[issue_receipts]) }
          let(:customer) { create(:customer, organization:) }

          it "enqueues a payment receipt job" do
            result = nil

            expect { result = service.call }.to have_enqueued_job(PaymentReceipts::CreateJob).with(Payment.last).exactly(:once)
            expect(result.payment).to eq(Payment.last)
          end
        end
      end

      context "when an invoice other than a credit purchase is hidden until its payment" do
        context "when it is a v1 top-up invoice" do
          let(:invoice) { create(:invoice, :credit, :open, customer:, organization:, total_amount_cents: 10000) }
          let(:wallet_transaction) do
            create(:wallet_transaction, wallet: create(:wallet, customer:, organization:), invoice:,
              source: :manual, status: :pending, invoice_requires_successful_payment: true)
          end

          before { create(:fee, fee_type: :credit, invoice:, invoiceable: wallet_transaction, amount_cents: 10000) }

          it "records the payment and settles the top-up" do
            result = service.call

            expect(result).to be_success
            expect(result.payment).to have_attributes(payable: invoice, amount_cents: 10000, payment_type: "manual")
            expect(invoice.reload.payment_status).to eq("succeeded")
            expect(Invoices::PrepaidCreditJob).to have_been_enqueued.with(invoice, :succeeded)
          end
        end

        context "when it is the invoice of a payment-gated subscription" do
          let(:subscription) do
            create(:subscription, :incomplete, :with_activation_rules,
              activation_rules_config: [{type: "payment", timeout_hours: 48, status: "pending"}],
              customer:, organization:)
          end
          let(:invoice) { create(:invoice, customer:, organization:, total_amount_cents: 10000, status: :open) }

          before { create(:invoice_subscription, invoice:, subscription:) }

          it "records the payment and resolves the activation" do
            result = service.call

            expect(result).to be_success
            expect(result.payment).to have_attributes(payable: invoice, amount_cents: 10000, payment_type: "manual")
            expect(invoice.reload.payment_status).to eq("succeeded")
            expect(Subscriptions::ActivationRules::Payment::ResolveJob).to have_been_enqueued.with(subscription, invoice, :succeeded)
          end
        end
      end

      context "when invoice's payment request is succeeded" do
        let(:payment_request) { create(:payment_request, payment_status: "succeeded") }

        before do
          create(:payment_request_applied_invoice, invoice:, payment_request:)
        end

        it "returns validation failure" do
          result = service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ValidationFailure)
        end
      end

      context "when payment amount cents is greater than invoice's remaining amount cents" do
        let(:amount_cents) { 10001 }

        it "returns validation failure" do
          result = service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ValidationFailure)
        end
      end

      context "when amount_cents in missing" do
        let(:params) { {invoice_id:, amount_in_cents: 123, reference: "ref1", paid_at:} }

        it "returns a validation failure" do
          result = service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages[:amount_cents]).to eq(["invalid_value"])
        end
      end

      context "when reference in missing" do
        let(:params) { {invoice_id:, amount_cents: 123, paid_at:} }

        it "returns a validation failure" do
          result = service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages[:reference]).to eq(["value_is_mandatory"])
        end
      end

      context "when invoice_id in missing" do
        let(:params) { {amount_cents: 123, paid_at:} }

        it "returns a validation failure" do
          result = service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages[:invoice_id]).to eq(["value_is_mandatory"])
        end
      end

      context "when paid_at format is invalid" do
        let(:paid_at) { "invalid_date" }

        it "returns a validation failure" do
          result = service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages[:paid_at]).to eq(["invalid_date"])
        end
      end

      context "when paid_at format is valid but different format" do
        let(:paid_at) { "2024-01-20" }

        it "creates a payment with valid date" do
          result = service.call

          expect(result).to be_success
          expect(result.payment.payment_type).to eq("manual")
          expect(result.payment.created_at).to eq(paid_at)
        end
      end

      context "when payment amount cents is smaller than invoice remaining amount cents" do
        let(:amount_cents) { 2000 }

        it "creates a payment" do
          result = service.call

          expect(result).to be_success
          expect(result.payment.payment_type).to eq("manual")
          expect(result.payment.created_at).to eq(paid_at)
        end

        it "updates invoice's total paid amount cents" do
          result = service.call
          expect(result.payment.payable.total_paid_amount_cents).to eq(amount_cents)
        end

        context "when issue_receipts_enabled is true" do
          before { organization.update!(premium_integrations: %w[issue_receipts]) }

          it "enqueues a payment receipt job" do
            expect { service.call }.to have_enqueued_job(PaymentReceipts::CreateJob)
          end
        end

        context "when there is an integration customer" do
          let(:integration) do
            create(
              :netsuite_integration,
              organization:,
              settings: {
                account_id: "acc_12345",
                client_id: "cli_12345",
                script_endpoint_url: Faker::Internet.url,
                sync_payments: true
              }
            )
          end

          before { create(:netsuite_customer, integration:, customer:) }

          it "enqueues an aggregator payment job" do
            expect { service.call }.to have_enqueued_job(Integrations::Aggregator::Payments::CreateJob)
          end
        end
      end

      context "when payment amount cents is equal to invoice remaining amount cents" do
        let(:amount_cents) { 10000 }

        it "creates a payment" do
          result = service.call

          expect(result).to be_success
          expect(result.payment.payment_type).to eq("manual")
        end

        it "updates invoice's total paid amount cents" do
          result = service.call

          expect(result.payment.payable.total_paid_amount_cents).to eq(amount_cents)
        end

        it "updates invoice's payment status to suceeded" do
          result = service.call

          expect(result.payment.payable.payment_status).to eq("succeeded")
          expect(SendWebhookJob).to have_been_enqueued.with(
            "invoice.payment_status_updated",
            invoice
          )
        end

        it "produces an activity log" do
          payment = described_class.call(organization:, params:).payment

          expect(Utils::ActivityLog).to have_produced("payment.recorded").after_commit.with(payment)
        end

        context "when issue_receipts_enabled is true" do
          before { organization.update!(premium_integrations: %w[issue_receipts]) }

          it "enqueues a payment receipt job" do
            expect { service.call }.to have_enqueued_job(PaymentReceipts::CreateJob)
          end
        end
      end

      context "when invoice has offset amounts from credit notes" do
        let(:invoice) { create(:invoice, customer:, organization:, total_amount_cents: 10000, status: :finalized) }
        let(:credit_note) do
          create(
            :credit_note,
            invoice:,
            customer:,
            offset_amount_cents: 3000,
            credit_amount_cents: 0,
            refund_amount_cents: 0,
            total_amount_cents: 3000,
            status: :finalized
          )
        end
        let(:invoice_settlement) do
          create(
            :invoice_settlement,
            target_invoice: invoice,
            source_credit_note: credit_note,
            settlement_type: :credit_note,
            amount_cents: 3000,
            organization:
          )
        end

        before { invoice_settlement }

        context "when payment covers remaining amount after offset" do
          let(:amount_cents) { 7000 } # 10000 total - 3000 offset = 7000 remaining

          it "marks invoice as paid" do
            result = service.call

            expect(result).to be_success
            expect(result.payment.payable.payment_status).to eq("succeeded")
          end

          it "updates total_paid_amount_cents correctly" do
            result = service.call

            expect(result.payment.payable.total_paid_amount_cents).to eq(7000)
          end

          it "sends payment status updated webhook" do
            service.call

            expect(SendWebhookJob).to have_been_enqueued.with(
              "invoice.payment_status_updated",
              invoice
            )
          end
        end

        context "when payment is less than remaining amount after offset" do
          let(:amount_cents) { 5000 }

          it "does not mark invoice as paid" do
            result = service.call

            expect(result).to be_success
            expect(result.payment.payable.payment_status).not_to eq("succeeded")
          end

          it "updates total_paid_amount_cents correctly" do
            result = service.call

            expect(result.payment.payable.total_paid_amount_cents).to eq(5000)
          end
        end
      end

      context "when invoice has partial payment and offset" do
        let(:invoice) do
          create(
            :invoice,
            customer:,
            organization:,
            total_amount_cents: 10000,
            total_paid_amount_cents: 3000,
            status: :finalized
          )
        end
        let(:credit_note) do
          create(
            :credit_note,
            invoice:,
            customer:,
            offset_amount_cents: 2000,
            status: :finalized
          )
        end

        before do
          create(
            :payment,
            payable: invoice,
            organization:,
            customer:,
            amount_cents: 3000,
            status: "succeeded",
            payable_payment_status: "succeeded"
          )

          create(
            :invoice_settlement,
            target_invoice: invoice,
            source_credit_note: credit_note,
            settlement_type: :credit_note,
            amount_cents: 2000,
            organization:
          )
        end

        context "when final payment covers remaining" do
          let(:amount_cents) { 5000 } # 10000 - 3000 paid - 2000 offset = 5000

          it "marks invoice as paid" do
            result = service.call

            expect(result).to be_success
            expect(result.payment.payable.payment_status).to eq("succeeded")
            expect(result.payment.payable.total_paid_amount_cents).to eq(8000) # 3000 + 5000
          end
        end
      end
    end
  end

  describe "#call with concurrent payments", :premium, transaction: false do
    subject(:second_payment) { submit_overlapping_payments }

    let(:organization) { create(:organization) }
    let(:customer) { create(:customer, organization:) }
    let(:invoice) do
      create(:invoice, organization:, customer:, invoice_type:, status: :finalized, total_amount_cents: 10_000)
    end
    let(:first_amount_cents) { 10_000 }
    let(:second_amount_cents) { 10_000 }

    shared_examples "an invoice receiving two full payments" do
      it "records one payment and rejects the second" do
        expect_second_payment_to_be_refused(payment_status: "succeeded")
      end
    end

    shared_examples "an invoice that allows partial payments" do
      include_examples "an invoice receiving two full payments"

      context "when both partial payments together cover the full balance" do
        let(:first_amount_cents) { 4_000 }
        let(:second_amount_cents) { 6_000 }

        it "records both payments and marks the invoice as paid" do
          expect(second_payment).to be_success
          expect(invoice.payments.order(:reference).pluck(:reference, :amount_cents, :payable_payment_status))
            .to eq([["first", 4_000, "succeeded"], ["second", 6_000, "succeeded"]])
          expect(invoice.reload).to have_attributes(
            payment_status: "succeeded",
            total_paid_amount_cents: 4_000 + 6_000,
            total_due_amount_cents: 0
          )
        end
      end

      context "when both partial payments together exceed the balance" do
        let(:first_amount_cents) { 6_000 }
        let(:second_amount_cents) { 5_000 }

        it "rejects the second payment and leaves the balance partially paid" do
          expect_second_payment_to_be_refused(payment_status: "pending")
        end
      end
    end

    shared_examples "an invoice that requires full payment" do
      subject(:outcomes) do
        invoice_id = invoice.id
        organization_id = organization.id
        # Neither attempt writes, so synchronize their start rather than waiting for a database update.
        barrier = Concurrent::CyclicBarrier.new(2)
        threads = [[4_000, "first"], [6_000, "second"]].map do |amount_cents, reference|
          Thread.new do
            ApplicationRecord.with_connection do
              concurrent_organization = Organization.find(organization_id)
              raise "Partial payments did not start together" unless barrier.wait(5)

              described_class.call(organization: concurrent_organization, params: {invoice_id:, amount_cents:, reference:})
            end
          end
        end

        threads.map do |thread|
          raise "Partial payment did not finish" unless thread.join(5)

          thread.value
        end
      ensure
        threads&.each { |thread| thread.kill.join(1) if thread.alive? }
      end

      it "rejects each partial payment even if their sum covers the balance" do
        expect(outcomes).to all(have_attributes(success?: false, error: amount_validation_failure("invalid_amount")))
        expect(invoice.payments).to be_empty
        expect(invoice.reload).to have_attributes(
          payment_status: "pending",
          total_paid_amount_cents: 0,
          total_due_amount_cents: 10_000
        )
      end
    end

    context "when the invoice is for a subscription" do
      let(:invoice_type) { :subscription }

      it_behaves_like "an invoice that allows partial payments"
    end

    context "when the invoice is for a contract" do
      let(:invoice_type) { :contract }

      it_behaves_like "an invoice that allows partial payments"
    end

    context "when the invoice is for v1 prepaid credit" do
      let(:invoice_type) { :credit }

      it_behaves_like "an invoice receiving two full payments"
      it_behaves_like "an invoice that requires full payment"
    end

    context "when the invoice is for a finalized credit purchase" do
      let(:invoice_type) { :credit_purchase }
      let(:wallet) { create(:catalog_wallet, organization:, customer:, balance_cents: 5_000) }
      let(:wallet_transaction) do
        create(
          :catalog_wallet_transaction,
          :pending,
          organization:,
          catalog_wallet: wallet,
          invoice:,
          invoice_requires_successful_payment: false,
          purchase_amount_cents: 10_000,
          credit_amount_cents: 10_000
        )
      end

      before { create(:credit_purchase_fee, organization:, invoice:, wallet_transaction:, amount_cents: 10_000) }

      it_behaves_like "an invoice that requires full payment"

      it "records one payment and credits the wallet once" do
        expect_second_payment_to_be_refused(payment_status: "succeeded")
        expect(Invoices::ResolveCreditPurchasePaymentJob).to have_been_enqueued.with(invoice, :succeeded).once

        perform_enqueued_jobs(only: Invoices::ResolveCreditPurchasePaymentJob)

        expect(wallet_transaction.reload).to be_settled
        expect(wallet.reload.balance_cents).to eq(5_000 + 10_000)
      end
    end

    def submit_overlapping_payments
      invoice_id = invoice.id
      organization_id = organization.id
      second_params = {invoice_id:, amount_cents: second_amount_cents, reference: "second"}
      ready = Queue.new
      waiter = nil

      ApplicationRecord.with_connection do |connection|
        connection.transaction do
          described_class.call!(organization:, params: {invoice_id:, amount_cents: first_amount_cents, reference: "first"})
          waiter = Thread.new do
            ApplicationRecord.with_connection do |second_connection|
              second_connection.transaction do
                ready << second_connection.select_value("SELECT pg_backend_pid()")
                described_class.call(organization: Organization.find(organization_id), params: second_params)
              end
            end
          end
          pid = ready.pop(timeout: 5) || raise("Second payment did not start")

          # Without the fix, the second call waits at the update, after validating against the stale balance.
          wait_for_second_payment_to_block(connection, pid)
        end
      end

      raise "Second payment did not finish after the first committed" unless waiter.join(5)

      waiter.value
    ensure
      waiter.kill.join(1) if waiter&.alive?
    end

    def wait_for_second_payment_to_block(connection, pid)
      sql = "SELECT pg_backend_pid() = ANY(pg_blocking_pids(#{connection.quote(pid)}))"
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5

      ApplicationRecord.uncached do
        until connection.select_value(sql)
          raise "Second payment did not wait for the first transaction" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

          sleep(0.01)
        end
      end
    end

    def expect_second_payment_to_be_refused(payment_status:)
      expect(second_payment).not_to be_success
      expect(second_payment.error).to amount_validation_failure("value_is_out_of_range")
      expect(invoice.payments.pluck(:reference, :amount_cents, :payable_payment_status))
        .to eq([["first", first_amount_cents, "succeeded"]])
      expect(invoice.reload).to have_attributes(
        payment_status:,
        total_paid_amount_cents: first_amount_cents,
        total_due_amount_cents: 10_000 - first_amount_cents
      )
    end

    def amount_validation_failure(code)
      be_a(BaseService::ValidationFailure).and have_attributes(messages: {amount_cents: [code]})
    end
  end
end
