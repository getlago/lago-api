# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::VoidService do
  subject(:void_service) { described_class.new(invoice:, params:) }

  let(:params) { {} }

  describe "#call" do
    context "when invoice is nil" do
      let(:invoice) { nil }

      it "returns a failure" do
        result = void_service.call

        expect(result).not_to be_success

        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("invoice")
      end
    end

    context "when invoice is draft" do
      let(:invoice) { create(:invoice, :draft) }

      it "returns a failure" do
        result = void_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
        expect(result.error.code).to eq("not_voidable")
      end
    end

    context "when the invoice is voided" do
      let(:invoice) { create(:invoice, status: :voided) }

      it "returns a failure" do
        result = void_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
        expect(result.error.code).to eq("not_voidable")
      end
    end

    context "when the invoice is finalized" do
      let(:invoice) { create(:invoice, :subscription, subscriptions:, status: :finalized, payment_status:, payment_overdue: true) }
      let(:subscriptions) { create_list(:subscription, 1) }

      context "when the payment status is succeeded" do
        let(:payment_status) { :succeeded }

        it "voids the invoice" do
          result = void_service.call

          expect(result).to be_success
          expect(result.invoice).to be_voided
          expect(result.invoice.voided_at).to be_present
        end
      end

      context "when the payment status is not succeeded" do
        let(:payment_status) { [:pending, :failed].sample }

        it "voids the invoice" do
          result = void_service.call

          expect(result).to be_success
          expect(result.invoice).to be_voided
          expect(result.invoice.voided_at).to be_present
          # expect(result.invoice.balance_amount_cents).to eq(0)
        end

        it "enqueues a sync void invoice job" do
          expect do
            void_service.call
          end.to have_enqueued_job(Invoices::ProviderTaxes::VoidJob).with(invoice:)
        end

        context "when the invoice is in QuickBooks" do
          before do
            create(:integration_resource, integration: create(:quickbooks_integration), syncable: invoice, resource_type: :invoice)
          end

          it "enqueues the QuickBooks void" do
            expect { void_service.call }.to have_enqueued_job(Integrations::Aggregator::Invoices::VoidJob).with(invoice:)
          end
        end

        it "enqueues no QuickBooks void for an invoice in another accounting integration" do
          create(:integration_resource, integration: create(:xero_integration), syncable: invoice, resource_type: :invoice)

          expect { void_service.call }.not_to have_enqueued_job(Integrations::Aggregator::Invoices::VoidJob)
        end

        it "marks the invoice's payment overdue as false" do
          expect { void_service.call }.to change(invoice, :payment_overdue).from(true).to(false)
        end

        it "flags lifetime usage for refresh" do
          create(:usage_threshold, plan: subscriptions.first.plan)

          void_service.call

          expect(invoice.subscriptions.first.lifetime_usage.recalculate_invoiced_usage).to be(true)
        end

        it "produces an activity log" do
          described_class.call(invoice:)

          expect(Utils::ActivityLog).to have_produced("invoice.voided").after_commit.with(invoice)
        end

        context "with a provider payment awaiting funds" do
          let(:payment) { create(:payment, :awaiting_bank_transfer, payable: invoice, payable_payment_status: :processing) }

          before { payment }

          it "enqueues a job to cancel the provider payment" do
            expect { void_service.call }.to have_enqueued_job_after_commit(PaymentProviders::CancelPaymentJob).with(payment)
          end
        end

        context "with a pending provider payment" do
          let(:payment) { create(:payment, payable: invoice, payable_payment_status: :pending) }

          before { payment }

          it "enqueues a job to cancel the pending payment" do
            expect { void_service.call }.to have_enqueued_job_after_commit(PaymentProviders::CancelPaymentJob).with(payment)
          end
        end

        context "without an open provider payment" do
          before { create(:payment, payable: invoice, status: "failed", payable_payment_status: :failed) }

          it "does not enqueue a cancel job" do
            expect { void_service.call }.not_to have_enqueued_job(PaymentProviders::CancelPaymentJob)
          end
        end

        context "when a payment link was opened before the void" do
          let(:payment_intent) { create(:payment_intent, invoice:, status: :active, provider_session_id: "cs_test_123") }

          before { payment_intent }

          it "expires the link in the void transaction and closes its session after commit" do
            freeze_time do
              expect { void_service.call }
                .to have_enqueued_job_after_commit(PaymentIntents::ExpireJob).with(invoice, payment_intent)

              expect(payment_intent.reload).to be_expired
              expect(payment_intent.expires_at).to eq(Time.current)
            end
          end

          context "when the void fails" do
            before do
              allow(LifetimeUsages::FlagRefreshFromInvoiceService).to receive(:call)
                .and_return(BaseResult.new.service_failure!(code: "boom", message: "boom"))
            end

            it "keeps the link active and enqueues nothing" do
              result = nil

              expect { result = void_service.call }.not_to have_enqueued_job(PaymentIntents::ExpireJob)

              expect(result).not_to be_success
              expect(invoice.reload).to be_finalized
              expect(payment_intent.reload).to be_active
            end
          end
        end

        context "without a payment link" do
          it "enqueues no job to close a session" do
            expect { void_service.call }.not_to have_enqueued_job(PaymentIntents::ExpireJob)
          end
        end

        context "when the invoice has applied credits from the wallet" do
          let(:wallet) { create(:wallet, credits_balance: 100, balance_cents: 100) }
          let(:wallet_transaction) do
            create(:wallet_transaction,
              wallet:,
              invoice:,
              purchase_order_number: "PO-123",
              transaction_type: "outbound",
              amount: 100,
              credit_amount: 100)
          end

          before do
            wallet_transaction
            allow(WalletTransactions::RecreditService).to receive(:call).and_call_original
          end

          it "recredits the wallet transaction" do
            void_service.call
            expect(WalletTransactions::RecreditService).to have_received(:call).with(wallet_transaction: wallet_transaction)
            expect(wallet.wallet_transactions.count).to eq(2)
            expect(wallet.reload.credits_balance).to eq(200)
            expect(wallet.wallet_transactions.inbound.last.purchase_order_number).to eq(wallet_transaction.purchase_order_number)
          end
        end

        context "when the invoice has applied credits from inactive wallet" do
          let(:wallet) { create(:wallet, credits_balance: 100, balance_cents: 100) }
          let(:wallet_transaction) { create(:wallet_transaction, wallet:, invoice:, transaction_type: "outbound", amount: 100, credit_amount: 100) }

          before do
            wallet_transaction
            allow(WalletTransactions::RecreditService).to receive(:call).and_call_original
          end

          it "dont recredit the wallet transaction" do
            wallet.mark_as_terminated!
            void_service.call
            expect(WalletTransactions::RecreditService).not_to have_received(:call)
            expect(wallet.wallet_transactions.count).to eq(1)
            expect(wallet.reload.credits_balance).to eq(100)
          end
        end

        context "when the invoice has credits from applied coupons" do
          let(:coupon) { create(:coupon) }
          let(:applied_coupon) { create(:applied_coupon, coupon: coupon) }
          let!(:credit) { create(:credit, invoice: invoice, applied_coupon: applied_coupon) }

          before do
            allow(AppliedCoupons::RecreditService).to receive(:call!).and_call_original
          end

          it "calls the recredit service for applied coupons" do
            void_service.call
            expect(AppliedCoupons::RecreditService).to have_received(:call!).with(credit: credit)
          end
        end

        context "when the invoice has credits from credit notes" do
          let(:credit_note) { create(:credit_note) }
          let!(:credit) { create(:credit, invoice: invoice, credit_note: credit_note) }

          before do
            allow(CreditNotes::RecreditService).to receive(:call!).and_call_original
          end

          it "dont call the recredit service for credit notes" do
            void_service.call
            expect(CreditNotes::RecreditService).not_to have_received(:call!).with(credit: credit)
          end
        end

        context "when invoice is a purchase credits invoice" do
          let(:invoice) { create(:invoice, :credit, status: :finalized, payment_status:, payment_overdue: true) }
          let(:payment_status) { [:pending, :failed].sample }
          let(:wallet) { create(:wallet, credits_balance: 100, balance_cents: 100) }
          let(:wallet_transaction) { create(:wallet_transaction, wallet:, invoice:, transaction_type: "inbound", amount: 100, credit_amount: 100) }

          before do
            wallet_transaction
            allow(WalletTransactions::RecreditService).to receive(:call).and_call_original
          end

          it "voids the invoice" do
            result = void_service.call

            expect(result).to be_success
            expect(result.invoice).to be_voided
            expect(result.invoice.voided_at).to be_present
          end

          it "does not recredit the wallet transaction" do
            void_service.call

            expect(wallet.wallet_transactions.count).to eq(1)
            expect(wallet.reload.credits_balance).to eq(100)
            expect(WalletTransactions::RecreditService).not_to have_received(:call)
          end

          it "does not fail a settled top-up" do
            create(:credit_fee, invoice:, wallet_transaction:)

            void_service.call

            expect(wallet_transaction.reload).to be_settled
          end

          context "when its top-up is still pending" do
            # Found through the credit fee, as Invoices::PrepaidCreditJob does
            let(:pending_top_up) do
              create(:wallet_transaction, wallet:, status: :pending, settled_at: nil, transaction_status: :purchased, amount: 50, credit_amount: 50)
            end
            let(:other_pending_top_up) do
              create(:wallet_transaction, wallet:, status: :pending, settled_at: nil, transaction_status: :purchased, amount: 20, credit_amount: 20)
            end

            before do
              create(:credit_fee, invoice:, wallet_transaction: pending_top_up)
              other_pending_top_up
            end

            it "fails the pending top-up and sends its webhook" do
              void_service.call

              expect(pending_top_up.reload).to be_failed
              expect(pending_top_up.failed_at).to be_present
              expect(SendWebhookJob).to have_been_enqueued.with("wallet_transaction.updated", pending_top_up)
            end

            it "leaves the pending top-ups of other invoices alone" do
              void_service.call

              expect(other_pending_top_up.reload).to be_pending
            end

            context "when a partial payment expired the link and its page is not closed yet" do
              let(:payment_intent) { create(:payment_intent, invoice:, provider_session_id: "cs_old") }
              let(:stripe_provider) { create(:stripe_provider, organization: invoice.organization) }

              before do
                invoice.customer.update!(payment_provider: "stripe")
                create(:stripe_customer, customer: invoice.customer, payment_provider: stripe_provider)
                payment_intent
                Invoices::UpdateService.call!(invoice:, params: {total_paid_amount_cents: 1})
                allow(::Stripe::Checkout::Session).to receive(:retrieve)
                  .and_return(::Stripe::Checkout::Session.construct_from(status: "open"))
                allow(::Stripe::Checkout::Session).to receive(:expire)
              end

              it "closes the page before failing the top-up" do
                expect(payment_intent.reload).to be_expired

                expect(void_service.call).to be_success

                expect(::Stripe::Checkout::Session).to have_received(:expire).with("cs_old", {}, anything)
                expect(pending_top_up.reload).to be_failed
              end

              context "when Stripe cannot be reached" do
                before do
                  allow(::Stripe::Checkout::Session).to receive(:expire).and_raise(::Stripe::APIConnectionError.new("timeout"))
                end

                it "does not void the invoice, so it can be retried" do
                  result = void_service.call

                  expect(result.error.code).to eq("payment_link_expiration_failed")
                  expect(invoice.reload).to be_finalized
                  expect(pending_top_up.reload).to be_pending
                end
              end
            end

            context "when a payment link was opened before the void" do
              let(:payment_intent) { create(:payment_intent, invoice:, status: :active) }

              before { payment_intent }

              it "expires the payment link, so it cannot settle the failed top-up" do
                void_service.call

                expect(payment_intent.reload).to be_expired
                expect(pending_top_up.reload).to be_failed
              end

              it "expires it synchronously, without a job to close the session" do
                expect { void_service.call }.not_to have_enqueued_job(PaymentIntents::ExpireJob)
              end

              context "when the provider refuses to expire it" do
                before do
                  allow(PaymentIntents::ExpireService).to receive(:call!)
                    .and_raise(BaseService::ServiceFailure.new(BaseResult.new, code: "stripe_error", error_message: "boom"))
                end

                it "does not void the invoice, so the link cannot pay a failed top-up" do
                  result = void_service.call

                  expect(result).not_to be_success
                  expect(invoice.reload).to be_finalized
                  expect(pending_top_up.reload).to be_pending
                end
              end

              context "when Stripe cannot be reached" do
                before do
                  allow(PaymentIntents::ExpireService).to receive(:call!).and_raise(::Stripe::APIConnectionError.new("timeout"))
                end

                it "fails cleanly without voiding, so it can be retried" do
                  result = void_service.call

                  expect(result).not_to be_success
                  expect(result.error.code).to eq("payment_link_expiration_failed")
                  expect(invoice.reload).to be_finalized
                  expect(pending_top_up.reload).to be_pending
                end
              end

              context "when a provider called over HTTP cannot be reached" do
                before do
                  allow(PaymentIntents::ExpireService).to receive(:call!)
                    .and_raise(LagoHttpClient::HttpError.new(503, "{}", URI("https://api.whop.com/api/v1/checkout_configurations/ch_1")))
                end

                it "fails cleanly without voiding, so it can be retried" do
                  result = void_service.call

                  expect(result).not_to be_success
                  expect(result.error.code).to eq("payment_link_expiration_failed")
                  expect(invoice.reload).to be_finalized
                end
              end

              context "when the customer's payment provider was removed" do
                let(:payment_intent) { create(:payment_intent, invoice:, status: :active, provider_session_id: "cs_test_123") }

                before { invoice.customer.update!(payment_provider: nil) }

                it "expires the link on Lago's side and voids the invoice" do
                  result = void_service.call

                  expect(result).to be_success
                  expect(invoice.reload).to be_voided
                  expect(payment_intent.reload).to be_expired
                  expect(pending_top_up.reload).to be_failed
                end
              end

              context "when the customer moved to a provider that cannot expire links" do
                before do
                  allow(PaymentIntents::ExpireService).to receive(:call!)
                    .and_raise(ArgumentError, "Invoices::Payments::GocardlessService: :expire_payment_url is not declared in RESULTS")
                end

                it "expires the link on Lago's side and voids the invoice" do
                  result = void_service.call

                  expect(result).to be_success
                  expect(payment_intent.reload).to be_expired
                  expect(pending_top_up.reload).to be_failed
                end
              end

              context "when an unrelated ArgumentError is raised" do
                before { allow(PaymentIntents::ExpireService).to receive(:call!).and_raise(ArgumentError, "bug") }

                it "does not hide it" do
                  expect { void_service.call }.to raise_error(ArgumentError, "bug")
                end
              end
            end

            context "when its payment is still processing, as a SEPA debit" do
              before do
                create(:payment, payable: invoice, customer: invoice.customer, organization: invoice.organization,
                  status: "processing", payable_payment_status: :processing)
              end

              it "leaves the top-up pending for the provider's webhook to settle or fail" do
                void_service.call

                expect(pending_top_up.reload).to be_pending
                expect(SendWebhookJob).not_to have_been_enqueued.with("wallet_transaction.updated", pending_top_up)
              end
            end
          end
        end

        context "when a subscription invoice has a pending top-up fee" do
          let(:payment_status) { :pending }
          let(:pending_top_up) do
            create(:wallet_transaction, status: :pending, settled_at: nil, transaction_status: :purchased)
          end

          before { create(:credit_fee, invoice:, wallet_transaction: pending_top_up) }

          it "leaves the top-up alone" do
            void_service.call

            expect(pending_top_up.reload).to be_pending
          end
        end
      end
    end

    describe "when generate credit note is true" do
      let(:params) { {generate_credit_note: true} }

      context "when invoice is nil" do
        let(:invoice) { nil }

        it "returns a failure" do
          result = void_service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::NotFoundFailure)
          expect(result.error.resource).to eq("invoice")
        end
      end

      context "when the invoice is voided", :premium do
        let(:invoice) { create(:invoice, status: :voided) }

        it "returns a failure" do
          result = void_service.call
          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
          expect(result.error.code).to eq("not_voidable")
        end
      end

      context "when the invoice is a credit purchase", :premium do
        let(:invoice) do
          create(:invoice, :credit_purchase, status: :finalized, payment_status: :pending, fees_amount_cents: 1000,
            sub_total_including_taxes_amount_cents: 1000, total_amount_cents: 1000)
        end

        before { create(:credit_purchase_fee, invoice:, amount_cents: 1000, precise_amount_cents: 1000) }

        it "voids the invoice without creating a credit note" do
          expect { void_service.call }.not_to change(CreditNote, :count)

          expect(invoice.reload).to be_voided
        end

        context "when the void asks for a credit amount" do
          let(:params) { {generate_credit_note: true, credit_amount: 100} }

          it "fails without voiding the invoice" do
            result = nil
            expect { result = void_service.call }.not_to change(CreditNote, :count)

            expect(result.error).to be_a(BaseService::ValidationFailure)
            expect(result.error.messages).to eq({credit_refund_amount: ["total_amount_exceeds_invoice_amount"]})
            expect(invoice.reload).to be_finalized
          end
        end
      end

      context "when a contract wallet paid before tax", :premium do
        let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
        let(:fee_count) { 1 }
        let(:gross) { 100 }
        let(:coverage) { 50 }
        let(:net) { fee_count * (gross - coverage) }
        let(:vat) { 10 } # 20% of the uncovered 50 cents.
        let(:invoice) do
          create(:invoice, organization:, invoice_type: :contract, status: :finalized, payment_status: :pending,
            fees_amount_cents: fee_count * gross, prepaid_credit_before_tax_amount_cents: fee_count * coverage,
            sub_total_excluding_taxes_amount_cents: net, taxes_amount_cents: vat,
            sub_total_including_taxes_amount_cents: net + vat, total_amount_cents: net + vat)
        end

        before do
          fees = create_list(:product_fee, fee_count, invoice:, subscription: nil, amount_cents: gross, precise_amount_cents: gross,
            precise_wallet_coverage_before_tax_amount_cents: coverage, taxes_amount_cents: vat, taxes_precise_amount_cents: vat)
          if vat.positive?
            tax = create(:tax, organization:, rate: 20)
            create(:fee_applied_tax, fee: fees.sole, tax:, amount_cents: vat, precise_amount_cents: vat)
            create(:invoice_applied_tax, invoice:, tax:, amount_cents: vat, fees_amount_cents: net)
          end
        end

        it "voids only the uncovered balance and its tax" do
          expect(void_service.call).to be_success
          expect(invoice.credit_notes.sole).to have_attributes(credit_status: "voided", total_amount_cents: 50 + 10)
          expect(invoice.reload.creditable_amount_cents).to eq(0)
        end

        context "when an earlier credit rounded up both the subtotal and VAT" do
          let(:gross) { 10_000 }
          let(:coverage) { 5_000 }
          let(:vat) { 1_000 } # 20% of the uncovered 5,000 cents

          before do
            CreditNotes::CreateService.call!(invoice:, reason: :other, credit_amount_cents: 1_263 + 253,
              items: [{fee_id: invoice.fees.sole.id, amount_cents: 2_525}])
          end

          # 2,525 / 2 and its 20% VAT round up to 1,263 and 253. That leaves 3,737 + 747.
          [4_484 / 2, 3_000, 4_484 - 1].each do |amount|
            context "with a requested credit of #{amount} cents" do
              let(:params) { {generate_credit_note: true, credit_amount: amount} }

              it "splits the booked balance between the requested credit and the void" do
                expect(invoice.reload.creditable_amount_cents).to eq(6_000 - 1_516)
                expect(void_service.call).to be_success

                tax = amount - (3_737.to_d * amount / 4_484).round
                expect(invoice.credit_notes.order(:sequential_id).pluck(:credit_status, :total_amount_cents, :taxes_amount_cents)).to eq([
                  ["available", 1_263 + 253, 253],
                  ["available", amount, tax],
                  ["voided", 4_484 - amount, 747 - tax]
                ])
                expect(invoice.reload.creditable_amount_cents).to be_zero
              end
            end
          end
        end

        context "when the requested cent is split between three untaxed fees" do
          let(:fee_count) { 3 }
          let(:coverage) { 10 }
          let(:vat) { 0 }
          let(:params) { {generate_credit_note: true, credit_amount: 1} }

          it "rounds once for the invoice and voids the exact balance" do
            expect(void_service.call).to be_success
            expect(invoice.credit_notes.order(:sequential_id).pluck(:total_amount_cents)).to eq([1, net - 1])
            expect(invoice.credit_notes.order(:sequential_id).map(&:wallet_adjustment_amount_cents)).to eq([0, 3 * 10])
            expect(invoice.reload.creditable_amount_cents).to eq(0)
          end

          it "preserves the single credited cent across the three CII lines" do
            expect(void_service.call).to be_success
            credit_note = invoice.credit_notes.order(:sequential_id).first
            xml = EInvoices::CreditNotes::Cii::CreateService.call!(credit_note:).xml
            lines = Nokogiri::XML(xml).remove_namespaces!.xpath("//IncludedSupplyChainTradeLineItem//LineTotalAmount")

            expect(lines.map { |line| line.text.to_d }).to match_array(["-0.01".to_d, 0, 0])
          end
        end

        context "with a requested credit of one quarter of the balance" do
          let(:params) { {generate_credit_note: true, credit_amount: 60 / 4} }

          it "credits the requested amount and voids the remainder without rounding up twice" do
            expect(void_service.call).to be_success
            expect(invoice.credit_notes.order(:sequential_id).pluck(:credit_status, :total_amount_cents)).to eq([
              ["available", 60 / 4], ["voided", 60 - 60 / 4]
            ])
            expect(invoice.credit_notes.sum(:taxes_amount_cents)).to eq(10)
            expect(invoice.reload.creditable_amount_cents).to eq(0)
          end
        end
      end

      context "when the invoice has progressive billing credits", :premium do
        let(:params) { {generate_credit_note: true, credit_amount: 200} }
        let(:organization) { create(:organization) }
        let(:customer) { create(:customer, organization:) }
        let(:plan) { create(:plan, organization:) }
        let(:subscription) { create(:subscription, customer:, organization:, plan:) }
        let(:invoice) do
          create(
            :invoice,
            customer:,
            organization:,
            invoice_type: :subscription,
            status: :finalized,
            payment_status: :pending,
            fees_amount_cents: 400,
            progressive_billing_credit_amount_cents: 200,
            sub_total_excluding_taxes_amount_cents: 200,
            sub_total_including_taxes_amount_cents: 200,
            total_amount_cents: 200
          )
        end
        let(:charge) { create(:standard_charge, plan:) }
        let(:invoice_subscription) do
          create(:invoice_subscription, invoice:, subscription:, organization:)
        end
        let(:fee) do
          create(
            :charge_fee,
            invoice:,
            subscription:,
            charge:,
            amount_cents: 400,
            precise_amount_cents: 400,
            precise_coupons_amount_cents: 0,
            taxes_amount_cents: 0,
            taxes_precise_amount_cents: 0
          )
        end

        before do
          invoice_subscription
          fee
        end

        it "creates the requested credit note from the net remaining amount" do
          result = void_service.call

          expect(result).to be_success
          expect(result.invoice).to be_voided

          credit_note = invoice.credit_notes.find_by!(credit_status: :available)
          expect(credit_note.total_amount_cents).to eq(200)
          expect(credit_note.credit_amount_cents).to eq(200)
          expect(credit_note.items.sole.amount_cents).to eq(200)
        end
      end

      context "when a credit note service fails", :premium do
        let(:invoice) do
          create(
            :invoice,
            status: :finalized,
            payment_status: :pending,
            fees_amount_cents: 100,
            sub_total_excluding_taxes_amount_cents: 100,
            sub_total_including_taxes_amount_cents: 100,
            total_amount_cents: 100
          )
        end

        before do
          create(
            :fee,
            invoice:,
            amount_cents: 100,
            precise_amount_cents: 100,
            taxes_amount_cents: 0,
            taxes_precise_amount_cents: 0
          )
        end

        context "when the estimate fails" do
          before do
            allow(CreditNotes::EstimateService).to receive(:call)
              .and_return(CreditNotes::EstimateService::Result.new.not_allowed_failure!(code: "invalid_type_or_status"))
          end

          it "returns the failure and keeps the invoice finalized" do
            result = void_service.call

            expect(result).not_to be_success
            expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
            expect(result.error.code).to eq("invalid_type_or_status")
            expect(invoice.reload).to be_finalized
            expect(invoice.credit_notes).to be_empty
          end
        end

        context "when the credit note creation fails" do
          before do
            allow(CreditNotes::CreateService).to receive(:call)
              .and_return(CreditNotes::CreateService::Result.new.not_allowed_failure!(code: "invalid_type_or_status"))
          end

          it "returns the failure and keeps the invoice finalized" do
            result = void_service.call

            expect(result).not_to be_success
            expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
            expect(result.error.code).to eq("invalid_type_or_status")
            expect(invoice.reload).to be_finalized
            expect(invoice.credit_notes).to be_empty
          end
        end

        context "when the credit note void fails" do
          before do
            allow(CreditNotes::VoidService).to receive(:call)
              .and_return(CreditNotes::VoidService::Result.new.not_allowed_failure!(code: "no_voidable_amount"))
          end

          it "returns the failure and rolls back the credit note" do
            result = void_service.call

            expect(result).not_to be_success
            expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
            expect(result.error.code).to eq("no_voidable_amount")
            expect(CreditNotes::VoidService).to have_received(:call).with(credit_note: an_instance_of(CreditNote))
            expect(invoice.reload).to be_finalized
            expect(invoice.credit_notes).to be_empty
          end
        end
      end
    end

    describe "guard against concurrent calls" do
      let(:invoice) { create(:invoice, status: :finalized) }

      context "with two threads racing on the same invoice", transaction: false do
        # Separate in-memory instances of the same database record
        let!(:invoice_instances) do
          Array.new(2) do
            inv = Invoice.find(invoice.id)

            allow(inv).to receive(:void!).and_wrap_original do |original, *args|
              sleep(0.05)
              original.call(*args)
            end

            inv
          end
        end

        it "voids the invoice exactly once and rejects other attempts" do
          allow(LifetimeUsages::FlagRefreshFromInvoiceService).to receive(:call).and_call_original

          results = Concurrent::Array.new

          threads = invoice_instances.map do |inv|
            Thread.new do
              results << described_class.call(invoice: inv)
            end
          end

          threads.each(&:join)

          successes = results.count(&:success?)
          rejections = results.count { |r| !r.success? && r.error.code == "not_voidable" }

          expect(successes).to eq(1)
          expect(rejections).to eq(1)
          expect(invoice.reload).to be_voided
          expect(LifetimeUsages::FlagRefreshFromInvoiceService).to have_received(:call).once
        end
      end
    end
  end
end
