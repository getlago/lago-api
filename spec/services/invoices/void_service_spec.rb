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

        context "without an open provider payment" do
          before { create(:payment, payable: invoice, status: "failed", payable_payment_status: :failed) }

          it "does not enqueue a cancel job" do
            expect { void_service.call }.not_to have_enqueued_job(PaymentProviders::CancelPaymentJob)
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

            context "when a payment link was opened before the void" do
              let(:payment_intent) { create(:payment_intent, invoice:, status: :active) }

              before { payment_intent }

              it "expires the payment link, so it cannot settle the failed top-up" do
                void_service.call

                expect(payment_intent.reload).to be_expired
                expect(pending_top_up.reload).to be_failed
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

      context "when splitting an invoice with a coupon on the subscription only", :premium do
        let(:organization) { create(:organization) }
        let(:customer) { create(:customer, organization:) }
        let(:subscription) { create(:subscription, customer:, organization:) }
        let(:invoice) do
          create(:invoice, organization:, customer:, invoice_type: :subscription, status: :finalized,
            payment_status: :pending, version_number: 3, currency: "EUR", total_paid_amount_cents: 0,
            fees_amount_cents: 300, sub_total_excluding_taxes_amount_cents: 300, coupons_amount_cents: 0, taxes_amount_cents: 0)
        end

        before do
          create(:fee, invoice:, subscription:, amount_cents: 100, precise_amount_cents: 100, taxes_amount_cents: 0, taxes_precise_amount_cents: 0, taxes_rate: 0)
          create(:charge_fee, invoice:, subscription:, amount_cents: 200, precise_amount_cents: 200, taxes_amount_cents: 0, taxes_precise_amount_cents: 0, taxes_rate: 0)
          coupon = create(:coupon, organization:, amount_cents: discount, allowed_fee_types: ["subscription"])
          create(:applied_coupon, coupon:, customer:, amount_cents: discount)
          Credits::AppliedCouponsService.call!(invoice: invoice.reload)
          Invoices::ComputeAmountsFromFees.call!(invoice:).invoice.save!
        end

        [[80, 114], [60, 130]].each do |coupon, requested|
          context "with a #{coupon} cent coupon and a #{requested} cent credit" do
            let(:discount) { coupon }
            let(:params) { {generate_credit_note: true, credit_amount: requested} }

            it "splits the original fees and discount without gaining or losing a cent" do
              expect(void_service.call).to be_success
              notes = invoice.credit_notes.order(:sequential_id)
              expect(notes.map(&:total_amount_cents)).to eq([requested, 300 - discount - requested])
              expect(notes.last).to be_voided
              expect(notes.sum(&:coupons_adjustment_amount_cents)).to eq(discount)
              invoice.fees.each do |fee|
                items = notes.flat_map(&:items).select { it.fee_id == fee.id }
                expect(items.sum(&:precise_amount_cents)).to eq(fee.amount_cents)
                expect(items.sum(&:amount_cents)).to eq(fee.amount_cents)
              end
            end
          end
        end
      end

      context "when splitting fees at different VAT rates", :premium do
        let(:organization) { create(:organization) }
        let(:customer) { create(:customer, organization:) }
        let(:invoice) do
          create(:invoice, organization:, customer:, invoice_type: :one_off, status: :finalized,
            payment_status: :pending, version_number: 3, total_paid_amount_cents: 0)
        end
        let(:params) { {generate_credit_note: true, credit_amount: 10} }

        [[5, 20], [20, 5]].each do |rates|
          context "with the #{rates.first}% fee first" do
            before do
              rates.each_with_index do |rate, index|
                tax = create(:tax, organization:, rate:)
                fee = create(:fee, invoice:, amount_cents: 22, precise_amount_cents: 22, created_at: invoice.created_at + index.seconds)
                Fees::ApplyTaxesService.call!(fee:, tax_codes: [tax.code])
                fee.save!
              end
              Invoices::ComputeAmountsFromFees.call!(invoice: invoice.reload).invoice.save!
            end

            it "preserves the invoice VAT regardless of which fee gets the rounding cent" do
              expect(void_service.call).to be_success
              notes = invoice.credit_notes.order(:sequential_id)
              # 22 × 5% + 22 × 20% = 5.5 cents, rounded once on the invoice.
              expect(notes.map(&:total_amount_cents)).to eq([10, 22 + 22 + 6 - 10])
              expect(notes.sum(&:taxes_amount_cents)).to eq(6)
            end
          end
        end
      end

      context "when a voided note exhausted one fee but left a cent of its VAT", :premium do
        let(:organization) { create(:organization) }
        let(:customer) { create(:customer, organization:) }
        let(:invoice) do
          create(:invoice, organization:, customer:, invoice_type: :one_off, status: :finalized,
            payment_status: :pending, version_number: 3, total_paid_amount_cents: 0)
        end

        before do
          fees = [5, 20].map do |rate|
            tax = create(:tax, organization:, rate:)
            fee = create(:fee, invoice:, amount_cents: 22, precise_amount_cents: 22)
            Fees::ApplyTaxesService.call!(fee:, tax_codes: [tax.code])
            fee.save!
            fee
          end
          Invoices::ComputeAmountsFromFees.call!(invoice: invoice.reload).invoice.save!
          # 22 × 20% rounds to 4 on the first note, but the invoice booked 6 across both rates.
          note = CreditNotes::CreateService.call!(invoice:, items: [{fee_id: fees.last.id, amount_cents: 22}],
            credit_amount_cents: 22 + 4, reason: :other).credit_note
          CreditNotes::VoidService.call!(credit_note: note)
        end

        [0, 10, 12, 23].each do |requested|
          context "with #{requested} cents requested" do
            let(:params) { {generate_credit_note: true, credit_amount: requested} }

            it "settles the remaining 22 cents and both VAT cents at their original rates" do
              expect(void_service.call).to be_success
              notes = invoice.credit_notes.order(:sequential_id)
              expect(notes.map(&:total_amount_cents)).to eq([26, requested, 22 + 2 - requested].reject(&:zero?))
              expect(notes.last).to be_voided
              expect(notes.sum(&:taxes_amount_cents)).to eq(6)
              expect(notes.flat_map(&:applied_taxes).group_by(&:tax_rate).transform_values { it.sum(&:amount_cents) })
                .to eq({5.0 => 1, 20.0 => 5})
            end
          end
        end
      end

      context "when a wallet covered a fee with a fractional coupon", :premium do
        let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
        let(:customer) { create(:customer, organization:) }
        let(:invoice) do
          create(:invoice, organization:, customer:, invoice_type: :contract, status: :finalized, payment_status: :pending,
            version_number: 3, total_paid_amount_cents: 0, fees_amount_cents: 200, prepaid_credit_before_tax_amount_cents: 100,
            coupons_amount_cents: 1, taxes_amount_cents: 0, sub_total_excluding_taxes_amount_cents: 99,
            sub_total_including_taxes_amount_cents: 99, total_amount_cents: 99)
        end

        before do
          [100, 0].each do |coverage|
            create(:product_fee, invoice:, subscription: nil, amount_cents: 100, precise_amount_cents: 100,
              precise_coupons_amount_cents: "0.5", precise_wallet_coverage_before_tax_amount_cents: coverage,
              taxes_amount_cents: 0, taxes_precise_amount_cents: 0, taxes_rate: 0)
          end
        end

        [0, 40, 99].each do |requested|
          context "with #{requested} cents requested" do
            let(:params) { {generate_credit_note: true, credit_amount: requested} }

            it "matches the ordinary estimate and counts the coupon and wallet exactly once" do
              items = invoice.fees.map { |fee| {fee_id: fee.id, amount_cents: fee.amount_cents} }
              estimate = CreditNotes::EstimateService.call!(invoice:, items:).credit_note
              expect(estimate.total_amount_cents).to eq(200 - 100 - 1)
              expect(void_service.call).to be_success
              notes = invoice.credit_notes.order(:sequential_id)
              expect(notes.map(&:total_amount_cents)).to eq([requested, estimate.total_amount_cents - requested].reject(&:zero?))
              expect(notes.sum(&:coupons_adjustment_amount_cents)).to eq(1)
              expect(notes.sum(&:wallet_adjustment_amount_cents)).to eq(100)
            end
          end
        end
      end

      context "when the requested share leaves fractional cents on several fees", :premium do
        let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
        let(:customer) { create(:customer, organization:) }
        let(:params) { {generate_credit_note: true, credit_amount: 29} }
        let(:invoice) do
          create(:invoice, organization:, customer:, invoice_type: coverage.zero? ? :one_off : :contract,
            status: :finalized, payment_status: :pending, version_number: 3,
            fees_amount_cents: 100 + 3 * coverage, prepaid_credit_before_tax_amount_cents: 3 * coverage,
            sub_total_excluding_taxes_amount_cents: 100, taxes_amount_cents: 0, taxes_rate: 0,
            sub_total_including_taxes_amount_cents: 100, total_amount_cents: 100)
        end

        before do
          [50, 10, 40].each do |net|
            create(coverage.zero? ? :fee : :product_fee, invoice:, amount_cents: net + coverage, precise_amount_cents: net + coverage,
              precise_wallet_coverage_before_tax_amount_cents: coverage, taxes_amount_cents: 0, taxes_precise_amount_cents: 0, taxes_rate: 0)
          end
        end

        [0, 10].each do |wallet|
          context "with #{wallet} cents of before-tax coverage per fee" do
            let(:coverage) { wallet }

            it "credits 29 cents and voids exactly the other 71" do
              expect(void_service.call).to be_success
              credit, remainder = invoice.credit_notes.order(:sequential_id)
              expect(credit.credit_amount_cents).to eq(29)
              expect(remainder).to be_voided
              expect(remainder.total_amount_cents).to eq(100 - 29)
              expect(credit.items.sum(:amount_cents) + remainder.items.sum(:amount_cents)).to eq(invoice.fees_amount_cents)
            end
          end
        end
      end

      context "when a contract wallet paid before tax", :premium do
        let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
        let(:customer) { create(:customer, organization:) }
        let(:net) { 10_000 - coupon - wallet }
        let(:vat) { net / 5 } # 20% of the uncovered subtotal
        let(:invoice) do
          create(:invoice, organization:, customer:, invoice_type: :contract, status: :finalized, payment_status: :pending,
            fees_amount_cents: 10_000, coupons_amount_cents: coupon, prepaid_credit_before_tax_amount_cents: wallet,
            sub_total_excluding_taxes_amount_cents: net, taxes_amount_cents: vat, taxes_rate: 20,
            sub_total_including_taxes_amount_cents: net + vat, total_amount_cents: net + vat)
        end
        let(:params) { {generate_credit_note: true, credit_amount: amount} }
        let(:tax) { create(:tax, organization:, rate: 20) }
        let(:fee) do
          create(:product_fee, invoice:, subscription: nil, amount_cents: 10_000, precise_amount_cents: 10_000,
            precise_coupons_amount_cents: coupon, precise_wallet_coverage_before_tax_amount_cents: wallet, taxes_amount_cents: vat, taxes_rate: 20)
        end

        before do
          create(:fee_applied_tax, fee:, tax:, amount_cents: vat)
          create(:invoice_applied_tax, invoice:, tax:, amount_cents: vat)
        end

        # 1503 splits into 1252.5 of subtotal and 250.5 of tax. 1502 gives a fractional gross item.
        # With a coupon, the rounded coupon share can move a half-cent subtotal across the rounding boundary.
        [[0, 5_000, 1_503], [0, 5_000, 1_502], [1_000, 2_000, 15], [500, 500, 9]].each do |discount, coverage, requested|
          context "with a requested credit of #{requested} cents" do
            let(:amount) { requested }
            let(:coupon) { discount }
            let(:wallet) { coverage }

            it "credits exactly the request and voids the remaining balance" do
              expect(void_service.call).to be_success
              credit, remainder = invoice.credit_notes.order(:sequential_id)
              expect(credit).to have_attributes(credit_amount_cents: amount, balance_amount_cents: amount)
              expect(remainder).to be_voided
              expect(remainder.total_amount_cents).to eq(net + vat - amount)
              expect(credit.taxes_amount_cents + remainder.taxes_amount_cents).to eq(vat)
              expect(credit.items.sole.precise_amount_cents + remainder.items.sole.precise_amount_cents).to eq(10_000)
            end
          end
        end
      end

      context "when a before-tax wallet payment leaves two VAT rates", :premium do
        let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
        let(:customer) { create(:customer, organization:) }
        let(:invoice) do
          create(:invoice, organization:, customer:, invoice_type: :contract, status: :finalized, payment_status: :pending,
            fees_amount_cents: 220, prepaid_credit_before_tax_amount_cents: 20, sub_total_excluding_taxes_amount_cents: 200,
            taxes_amount_cents: 20, sub_total_including_taxes_amount_cents: 220, total_amount_cents: 220)
        end

        before do
          [5, 15].each_with_index do |rate, index|
            tax = create(:tax, organization:, rate:)
            # Each rate applies to exactly 110 - 10 = 100 cents.
            fee = create(:product_fee, invoice:, subscription: nil, amount_cents: 110, precise_amount_cents: 110,
              precise_wallet_coverage_before_tax_amount_cents: 10, taxes_amount_cents: rate, taxes_precise_amount_cents: rate,
              taxes_rate: rate, created_at: invoice.created_at + index.seconds)
            create(:fee_applied_tax, fee:, tax:, amount_cents: rate, precise_amount_cents: rate)
          end
          Invoices::ApplyTaxesService.call!(invoice: invoice.reload).invoice.save!
        end

        [23, 112].each do |requested|
          context "with a requested credit of #{requested} cents" do
            let(:params) { {generate_credit_note: true, credit_amount: requested} }

            it "reverses the booked VAT per rate across both notes" do
              expect(void_service.call).to be_success
              notes = invoice.credit_notes.order(:sequential_id)
              expect(notes.map(&:total_amount_cents)).to eq([requested, 220 - requested])
              expect(notes.flat_map(&:applied_taxes).group_by(&:tax_rate).transform_values { it.sum(&:amount_cents) })
                .to eq(invoice.applied_taxes.pluck(:tax_rate, :amount_cents).to_h)
            end
          end
        end
      end

      context "when three VAT rates round in different directions after wallet coverage", :premium do
        let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
        let(:customer) { create(:customer, organization:) }
        let(:invoice) do
          create(:invoice, organization:, customer:, invoice_type: :contract, status: :finalized, payment_status: :pending,
            version_number: 3, prepaid_credit_before_tax_amount_cents: 3 * 10, total_paid_amount_cents: 0)
        end
        let(:params) { {generate_credit_note: true, credit_amount: invoice.total_amount_cents - 1} }

        before do
          # VAT of 1.6, 5.5 and 444.4 cents books 2, 6 and 444 cents respectively.
          [[5, 32], [10, 55], [20, 2222]].each do |rate, net|
            tax = create(:tax, organization:, rate:)
            fee = create(:product_fee, invoice:, subscription: nil, amount_cents: net + 10, precise_amount_cents: net + 10,
              precise_wallet_coverage_before_tax_amount_cents: 10)
            Fees::ApplyTaxesService.call!(fee:, tax_codes: [tax.code])
            fee.save!
          end
          Invoices::ComputeAmountsFromFees.call!(invoice: invoice.reload).invoice.save!
        end

        it "credits all the booked VAT without moving a cent between rates" do
          expect(void_service.call).to be_success
          credit, remainder = invoice.credit_notes.order(:sequential_id)
          expect(credit.total_amount_cents).to eq(invoice.total_amount_cents - 1)
          expect(credit.applied_taxes.order(:tax_rate).pluck(:tax_rate, :amount_cents)).to eq([[5, 2], [10, 6], [20, 444]])
          expect(remainder).to be_voided
          expect(remainder).to have_attributes(total_amount_cents: 1, taxes_amount_cents: 0)
        end
      end

      context "when a before-tax wallet payment leaves fractional credits across multiple fees", :premium do
        let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
        let(:customer) { create(:customer, organization:) }
        let(:params) { {generate_credit_note: true, credit_amount: requested} }
        let(:net) { wallets.sum { |wallet| 100 - wallet } }
        let(:vat) { net * rate / 100 }
        let(:invoice) do
          create(:invoice, organization:, customer:, invoice_type: :contract, status: :finalized, payment_status: :pending,
            fees_amount_cents: 100 * wallets.size, prepaid_credit_before_tax_amount_cents: wallets.sum,
            sub_total_excluding_taxes_amount_cents: net, taxes_amount_cents: vat, taxes_rate: rate,
            sub_total_including_taxes_amount_cents: net + vat, total_amount_cents: net + vat)
        end

        before do
          tax = create(:tax, organization:, rate:) if rate.positive?
          wallets.each_with_index do |wallet, index|
            fee_vat = (100 - wallet) * rate / 100
            fee = create(:product_fee, invoice:, subscription: nil, amount_cents: 100, precise_amount_cents: 100,
              precise_wallet_coverage_before_tax_amount_cents: wallet, taxes_amount_cents: fee_vat, taxes_rate: rate,
              created_at: invoice.created_at + index.seconds)
            create(:fee_applied_tax, fee:, tax:, amount_cents: fee_vat) if tax && fee_vat.positive?
          end
          create(:invoice_applied_tax, invoice:, tax:, amount_cents: vat) if tax
        end

        context "when each taxable fee rounds up to its full amount" do
          let(:wallets) { [100] + Array.new(9, 0) }
          let(:rate) { 20 }
          let(:requested) { net + vat - 4 } # 900 + 180 - 4 = 1076

          it "leaves the last tax cent for the remainder" do
            expect(void_service.call).to be_success
            credit, remainder = invoice.credit_notes.order(:sequential_id)

            # 900 * 1076 / 1080 rounds to 897, so the first note needs 1076 - 897 = 179 of tax.
            expect(credit).to have_attributes(credit_amount_cents: requested, taxes_amount_cents: vat - 1)
            expect(remainder).to be_voided
            expect(remainder).to have_attributes(total_amount_cents: 4, taxes_amount_cents: 1)
          end
        end

        # 4 / 160 and 6 / 240 credit 2.5 cents per fee. 24 / 192 credits 12.5 cents per fee.
        # At 199 / 200 only the fully covered middle fee has a whole cent left, but the other two still owe half a cent each.
        [[[20, 20], 0, 4], [[40, 0], 20, 24], [[20, 20, 20], 0, 6], [[0, 100, 0], 0, 199]].each do |coverage, tax_rate, amount|
          context "with #{coverage.size} fees, #{tax_rate}% tax and #{amount} cents requested" do
            let(:wallets) { coverage }
            let(:rate) { tax_rate }
            let(:requested) { amount }

            it "preserves the requested credit, invoice total and each fee's precise and whole cents" do
              expect(void_service.call).to be_success
              credit, remainder = invoice.credit_notes.order(:sequential_id)
              expect(credit.credit_amount_cents).to eq(requested)
              expect(remainder).to be_voided
              expect(remainder.total_amount_cents).to eq(net + vat - requested)
              expect(credit.taxes_amount_cents + remainder.taxes_amount_cents).to eq(vat)
              expect(credit.items.sum(&:amount_cents)).to eq(credit.items.sum(&:precise_amount_cents).round)
              [credit, remainder].each do |note|
                expect(note.items.sum(&:amount_cents) - note.wallet_adjustment_amount_cents + note.taxes_amount_cents)
                  .to eq(note.total_amount_cents)
              end

              invoice.fees.each do |fee|
                expect(fee.credit_note_items.sum(&:precise_amount_cents)).to eq(100)
                expect(fee.credit_note_items.sum(&:amount_cents)).to eq(100)
              end
            end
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
