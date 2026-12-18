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

              context "when the requested credit is invalid", :premium do
                let(:params) { {generate_credit_note: true, credit_amount: 1} }

                it "rejects the request before expiring the link" do
                  expect(void_service.call.error.messages).to eq({credit_refund_amount: ["total_amount_exceeds_invoice_amount"]})
                  expect(payment_intent.reload).to be_active
                  expect(invoice.reload).to be_finalized
                end
              end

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

      context "when splitting the invoice between a credit and a voided remainder", :premium do
        let(:organization) { create(:organization) }
        let(:customer) { create(:customer, organization:) }
        let(:invoice) do
          create(:invoice, organization:, customer:, invoice_type: :one_off, status: :finalized,
            payment_status: :pending, version_number: 3, total_paid_amount_cents: 0)
        end
        let(:params) { {generate_credit_note: true, credit_amount: requested} }

        shared_examples "a balanced split" do
          it "preserves the request, invoice total and each fee's precise and whole cents" do
            expect(void_service.call).to be_success
            notes = invoice.credit_notes.order(:sequential_id)
            expect(notes.map(&:total_amount_cents)).to eq([requested, invoice.total_amount_cents - requested])
            expect(notes.first.balance_amount_cents).to eq(requested)
            expect(notes.last).to be_voided
            expect(notes.sum(&:taxes_amount_cents)).to eq(invoice.taxes_amount_cents)
            expect(notes.sum(&:coupons_adjustment_amount_cents)).to eq(invoice.coupons_amount_cents)
            invoice.fees.each do |fee|
              expect(fee.credit_note_items.sum(:amount_cents)).to eq(fee.amount_cents)
              expect(fee.credit_note_items.sum(:precise_amount_cents)).to eq(fee.amount_cents)
            end
          end
        end

        context "when independent rounding would give the customer an extra cent" do
          let(:requested) { 29 }

          before do
            # 29% of 50, 10 and 40 rounds to 15 + 3 + 12 = 30.
            [50, 10, 40].each do |amount|
              create(:fee, invoice:, amount_cents: amount, precise_amount_cents: amount,
                taxes_amount_cents: 0, taxes_precise_amount_cents: 0, taxes_rate: 0)
            end
            Invoices::ComputeAmountsFromFees.call!(invoice: invoice.reload).invoice.save!
          end

          include_examples "a balanced split"
        end

        [
          # Fee amounts, precise credit per fee, number of earlier notes, credit booked per note.
          [[100, 100], "0.4", 1, 1],
          [[100, 100], "0.5", 1, 1],
          [[1, 1], "0.5", 1, 1],
          [[100], "1.4", 2, 1],
          [[100], "1.6", 2, 2],
          [[100], "1.4", 3, 1],
          [[100], "1.6", 3, 2],
          [[100], "1.4", 4, 1],
          [[100], "1.6", 4, 2],
          [[100], "1.4", 10, 1],
          [[100], "1.6", 10, 2],
          [[3], "1.4", 2, 1]
        ].each do |amounts, share, count, booked|
          context "with #{count} prior credits of #{share} cents per fee on #{amounts}" do
            remaining = amounts.sum - count * booked

            before do
              items = amounts.map do |amount|
                fee = create(:fee, invoice:, amount_cents: amount, precise_amount_cents: amount,
                  taxes_amount_cents: 0, taxes_precise_amount_cents: 0, taxes_rate: 0)
                {fee_id: fee.id, amount_cents: share}
              end
              Invoices::ComputeAmountsFromFees.call!(invoice: invoice.reload).invoice.save!
              count.times do
                note = CreditNotes::CreateService.call!(invoice: invoice.reload, reason: :other, credit_amount_cents: booked, items:).credit_note
                CreditNotes::VoidService.call!(credit_note: note)
              end
              invoice.reload
            end

            [0, amounts.sum / 2, remaining].uniq.each do |credit|
              context "with #{credit} cents requested" do
                let(:requested) { credit }

                it "settles the booked balance and preserves the precise fee amounts" do
                  expect(void_service.call).to be_success
                  notes = invoice.reload.credit_notes.order(:sequential_id)
                  expect(notes.map(&:total_amount_cents)).to eq([booked] * count + [requested, remaining - requested].reject(&:zero?))
                  expect(notes.sum(&:balance_amount_cents)).to eq(requested)
                  expect(notes.last.voided?).to eq(requested < remaining)
                  expect(notes.map(&:coupons_adjustment_amount_cents)).to all(eq(0))
                  expect(notes.map(&:sub_total_excluding_taxes_amount_cents)).to eq(notes.map(&:total_amount_cents))
                  notes.drop(count).each { |note| expect(note.display_items.sum(&:amount_cents)).to eq(note.total_amount_cents) }
                  invoice.fees.each do |fee|
                    expect(fee.credit_note_items.sum(:amount_cents)).to eq(fee.amount_cents)
                    expect(fee.credit_note_items.sum(:precise_amount_cents)).to eq(fee.amount_cents)
                  end
                end
              end
            end

            context "when the request exceeds the outstanding balance" do
              let(:requested) { remaining + 1 }

              it "leaves the invoice and its earlier notes untouched" do
                result = nil
                expect { result = void_service.call }.not_to change(CreditNote, :count)
                expect(result.error.messages).to eq({credit_refund_amount: ["total_amount_exceeds_invoice_amount"]})
                expect(invoice.reload).to be_finalized
              end
            end
          end
        end

        context "when a previous note rounded two half cents up" do
          let(:requested) { 100 + 100 - 1 }
          let(:subscription) { create(:subscription, customer:, organization:) }

          before do
            items = %i[fee charge_fee].map do |type|
              fee = create(type, invoice:, subscription:, amount_cents: 100, precise_amount_cents: 100, taxes_amount_cents: 0, taxes_rate: 0)
              {fee_id: fee.id, amount_cents: "0.5"}
            end
            Invoices::ComputeAmountsFromFees.call!(invoice: invoice.reload).invoice.save!
            note = CreditNotes::CreateService.call!(invoice:, credit_amount_cents: 1, items:).credit_note
            CreditNotes::VoidService.call!(credit_note: note)
          end

          it "shows the same 199 cents on the APIs and PDF without changing the fee balances" do
            expect(void_service.call).to be_success
            note = invoice.reload.credit_notes.order(:sequential_id).last
            v1 = V1::CreditNoteSerializer.new(note, includes: [:items]).serialize
            v2 = V2::CreditNoteSerializer.new(note, includes: [:items]).serialize
            expect(v1[:items].pluck(:amount_cents)).to match_array([99, 100])
            expect(v2[:items].pluck(:amount_cents)).to eq(v1[:items].pluck(:amount_cents))
            expect(run_graphql_field("CreditNote.items", note).map(&:amount_cents)).to match_array([99, 100])
            expect(CreditNoteDetailsHelper.new(note).rows.map(&:formatted_amount)).to match_array(["€0.99", "€1.00"])
            expect(note.items.map(&:amount_cents)).to eq([99, 99])
            expect(note.items.sum(&:precise_amount_cents)).to eq(requested)
          end
        end

        context "when a coupon applies only to the subscription fee" do
          let(:subscription) { create(:subscription, customer:, organization:) }

          before do
            invoice.update!(invoice_type: :subscription, fees_amount_cents: 300, sub_total_excluding_taxes_amount_cents: 300)
            create(:fee, invoice:, subscription:, amount_cents: 100, precise_amount_cents: 100, taxes_amount_cents: 0, taxes_rate: 0)
            create(:charge_fee, invoice:, subscription:, amount_cents: 200, precise_amount_cents: 200, taxes_amount_cents: 0, taxes_rate: 0)
            coupon = create(:coupon, organization:, amount_cents: discount, allowed_fee_types: ["subscription"])
            create(:applied_coupon, coupon:, customer:, amount_cents: discount)
            Credits::AppliedCouponsService.call!(invoice: invoice.reload)
            Invoices::ComputeAmountsFromFees.call!(invoice:).invoice.save!
          end

          context "when the entire discounted balance is requested" do
            let(:discount) { 80 }
            let(:requested) { 300 - discount }

            it "issues one credit without a voided remainder" do
              expect(void_service.call).to be_success
              expect(invoice.credit_notes.sole).to have_attributes(balance_amount_cents: requested,
                coupons_adjustment_amount_cents: discount)
            end
          end

          context "when an earlier note rounded both half-cent items up" do
            let(:discount) { 20 }
            let(:requested) { 100 }

            before do
              items = invoice.fees.map { |fee| {fee_id: fee.id, amount_cents: "0.5"} }
              note = CreditNotes::CreateService.call!(invoice:, reason: :other, credit_amount_cents: 1, items:).credit_note
              CreditNotes::VoidService.call!(credit_note: note)
            end

            it "preserves the full coupon across the three notes" do
              expect(void_service.call).to be_success
              notes = invoice.credit_notes.order(:sequential_id)
              expect(notes.map(&:total_amount_cents)).to eq([1, requested, 300 - discount - 1 - requested])
              expect(notes.sum(&:coupons_adjustment_amount_cents)).to eq(discount)
              expect(notes.sum(&:precise_coupons_adjustment_amount_cents)).to eq(discount)
            end
          end

          context "when an earlier note rounded up half a cent of net credit" do
            let(:discount) { 50 }
            let(:requested) { 0 }

            before do
              note = CreditNotes::CreateService.call!(invoice:, reason: :other, credit_amount_cents: 1,
                items: [{fee_id: invoice.fees.subscription.sole.id, amount_cents: 1}]).credit_note
              CreditNotes::VoidService.call!(credit_note: note)
            end

            it "credits only the remaining invoice balance" do
              expect(void_service.call).to be_success
              notes = invoice.credit_notes.order(:sequential_id)
              remainder = notes.last
              expect(remainder.total_amount_cents).to eq(300 - discount - 1)
              expect(remainder.sub_total_excluding_taxes_amount_cents).to eq(remainder.total_amount_cents)
              # The first cent splits equally between credit and coupon. Only the credit rounds up.
              expect(notes.map(&:coupons_adjustment_amount_cents)).to eq([0, discount])
              half = 1.to_d / 2
              expect(notes.map(&:precise_coupons_adjustment_amount_cents)).to eq([half, discount - half])
              expect(notes.map(&:precise_total)).to eq([half, 300 - discount - half])
            end

            [1, 100, 249].each do |credit|
              context "with a further credit of #{credit} cents" do
                let(:requested) { credit }

                it "splits the remaining net and preserves the precise discount" do
                  expect(void_service.call).to be_success
                  notes = invoice.credit_notes.order(:sequential_id).to_a
                  totals = [1, requested, 300 - discount - 1 - requested].reject(&:zero?)
                  expect(notes.map(&:total_amount_cents)).to eq(totals)
                  expect(notes.map(&:sub_total_excluding_taxes_amount_cents)).to eq(totals)
                  expect(notes.sum(&:precise_total)).to eq(300 - discount)
                  expect(notes.sum(&:coupons_adjustment_amount_cents)).to eq(discount)
                  expect(notes.sum(&:precise_coupons_adjustment_amount_cents)).to eq(discount)
                end
              end
            end
          end

          [[80, 114], [60, 130]].each do |coupon, credit|
            context "with a #{coupon} cent coupon and a #{credit} cent credit" do
              let(:discount) { coupon }
              let(:requested) { credit }

              include_examples "a balanced split"
            end
          end
        end

        context "when the provider booked more tax than the rate would yield" do
          let(:requested) { 103 }

          before do
            create(:anrok_customer, customer:)
            fees = create_list(:fee, 4, invoice:, amount_cents: 100, precise_amount_cents: 100)
            provider_taxes = fees.map do |fee|
              build(:tax_result, item_id: fee.id, tax_amount_cents: 3, tax_breakdown: [
                build(:tax_breakdown_item, name: "Sales tax", type: "tax", rate: "0.025", tax_amount: 3)
              ])
            end
            Invoices::ComputeAmountsFromFees.call!(invoice: invoice.reload, provider_taxes:).invoice.save!
          end

          it "preserves the provider's three cents per fee" do
            expect(void_service.call).to be_success
            expect(invoice.credit_notes.order(:sequential_id).pluck(:taxes_amount_cents)).to eq([3, 3 * 3])
          end

          include_examples "a balanced split"
        end

        context "when earlier notes each rounded a fraction of VAT down to zero" do
          let(:requested) { 0 }

          before do
            tax = create(:tax, organization:, rate: 20)
            fee = create(:fee, invoice:, amount_cents: 100, precise_amount_cents: 100)
            Fees::ApplyTaxesService.call!(fee:, tax_codes: [tax.code])
            fee.save!
            Invoices::ComputeAmountsFromFees.call!(invoice: invoice.reload).invoice.save!
            10.times do
              note = CreditNotes::CreateService.call!(invoice: invoice.reload, reason: :other, credit_amount_cents: 1,
                items: [{fee_id: fee.id, amount_cents: "1.4"}]).credit_note
              CreditNotes::VoidService.call!(credit_note: note)
            end
          end

          it "settles all the booked VAT and keeps the precise tax on the remaining fee" do
            expect(void_service.call).to be_success
            notes = invoice.reload.credit_notes.order(:sequential_id)
            remainder = notes.last
            expect(remainder.total_amount_cents).to eq(100 + 20 - 10)
            expect(remainder.sub_total_excluding_taxes_amount_cents).to eq(100 - 10)
            expect(remainder.taxes_amount_cents).to eq(20)
            expect(remainder.applied_taxes.sole.amount_cents).to eq(20)
            expect(remainder.precise_taxes_amount_cents).to eq((100 - 10 * BigDecimal("1.4")) * 20 / 100)
            expect(notes.sum(&:precise_taxes_amount_cents)).to eq(20)
          end

          it "reports the booked 90 cents plus 20 cents VAT in UBL and CII" do
            expect(void_service.call).to be_success
            credit_note = invoice.reload.credit_notes.order(:sequential_id).last
            ubl = Nokogiri::XML(EInvoices::CreditNotes::Ubl::CreateService.call!(credit_note:).xml).remove_namespaces!
            cii = Nokogiri::XML(EInvoices::CreditNotes::Cii::CreateService.call!(credit_note:).xml).remove_namespaces!
            expect(ubl.at_xpath("//LegalMonetaryTotal/LineExtensionAmount").text).to eq("-0.90")
            expect(ubl.at_xpath("//TaxTotal/TaxAmount").text).to eq("-0.20")
            expect(ubl.at_xpath("//TaxSubtotal/TaxableAmount").text).to eq("-0.90")
            expect(ubl.at_xpath("//TaxInclusiveAmount").text).to eq("-1.10")
            expect(ubl.at_xpath("//PayableAmount").text).to eq("-1.10")
            expect(cii.xpath("//LineTotalAmount").map(&:text)).to eq(["-0.90", "-0.90"])
            expect(cii.at_xpath("//GrandTotalAmount").text).to eq("-1.10")
          end
        end

        [[5, 20], [20, 5]].each do |rates|
          context "when the #{rates.first}% fee comes first" do
            let(:requested) { 10 }
            let(:fees) do
              rates.map.with_index do |rate, index|
                tax = create(:tax, organization:, rate:)
                fee = create(:fee, invoice:, amount_cents: 22, precise_amount_cents: 22, created_at: invoice.created_at + index.seconds)
                Fees::ApplyTaxesService.call!(fee:, tax_codes: [tax.code])
                fee.save!
                fee
              end
            end

            before do
              fees
              Invoices::ComputeAmountsFromFees.call!(invoice: invoice.reload).invoice.save!
            end

            include_examples "a balanced split"

            context "when the first note's tax rounds up to a cent" do
              let(:requested) { 4 }

              include_examples "a balanced split"
            end

            context "when a voided note exhausted the 20% fee but left a cent of VAT" do
              before do
                # VAT rounds to 6 on the invoice (1.1 + 4.4), but only 4 on the earlier note.
                note = CreditNotes::CreateService.call!(invoice:, reason: :other, credit_amount_cents: 22 + 4,
                  items: [{fee_id: fees.fetch(rates.index(20)).id, amount_cents: 22}]).credit_note
                CreditNotes::VoidService.call!(credit_note: note)
              end

              it "exports the remaining cent at each rate even though only one fee is left" do
                result = described_class.call(invoice:, params: {generate_credit_note: true})
                expect(result).to be_success
                credit_note = invoice.reload.credit_notes.order(:sequential_id).last
                xml = EInvoices::CreditNotes::Ubl::CreateService.call!(credit_note:).xml
                taxes = Nokogiri::XML(xml).remove_namespaces!.xpath("//TaxSubtotal")
                expect(taxes.to_h { |tax| [tax.at_xpath(".//Percent").text, tax.at_xpath("TaxAmount").text] })
                  .to eq("5.00" => "-0.01", "20.00" => "-0.01")
              end

              [0, 5, 6, 10, 12, 23].each do |credit|
                context "with #{credit} cents requested" do
                  let(:requested) { credit }

                  it "settles the remaining 22 cents and both VAT cents at their original rates" do
                    expect(void_service.call).to be_success
                    notes = invoice.credit_notes.order(:sequential_id)
                    expect(notes.map(&:total_amount_cents)).to eq([22 + 4, requested, 22 + 2 - requested].reject(&:zero?))
                    expect(notes.last).to be_voided
                    notes.each do |note|
                      expect(note.sub_total_excluding_taxes_amount_cents + note.taxes_amount_cents).to eq(note.total_amount_cents)
                    end
                    expect(notes.sum(&:taxes_amount_cents)).to eq(6)
                    expect(notes.sum(&:precise_taxes_amount_cents)).to eq(22.to_d * (5 + 20) / 100)
                    expect(notes.flat_map(&:applied_taxes).group_by(&:tax_rate).transform_values { it.sum(&:amount_cents) })
                      .to eq({5.0 => 1, 20.0 => 5})
                  end
                end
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

        context "when the progressive credit was applied to the fee" do
          let(:params) { {generate_credit_note: true, credit_amount: 50} }

          before { fee.update!(precise_coupons_amount_cents: 200, progressive_billing_credit_amount_cents: 200) }

          it "keeps the progressive discount on both notes without a coupon" do
            expect(void_service.call).to be_success
            notes = invoice.reload.credit_notes.order(:sequential_id)
            expect(notes.map(&:coupons_adjustment_amount_cents)).to eq([50, 200 - 50])
            expect(notes.map(&:total_amount_cents)).to eq([100 - 50, 300 - 150])
            ubl = Nokogiri::XML(EInvoices::CreditNotes::Ubl::CreateService.call!(credit_note: notes.last).xml).remove_namespaces!
            expect(ubl.at_xpath("//ChargeTotalAmount").text).to eq("1.50")
            expect(ubl.at_xpath("//PayableAmount").text).to eq("-1.50")
          end

          context "when earlier notes leave a positive balance but the precise net rounds to zero" do
            let(:params) { {generate_credit_note: true, credit_amount: 1} }

            before do
              # 200 - (3 × 49 + 51) = 2 booked cents, but 200 - (3 × 98.8 + 102.8) / 2 = 0.4.
              %w[98.8 98.8 98.8 102.8].each do |amount|
                note = CreditNotes::CreateService.call!(invoice: invoice.reload, credit_amount_cents: (amount.to_d / 2).round,
                  items: [{fee_id: fee.id, amount_cents: amount}]).credit_note
                CreditNotes::VoidService.call!(credit_note: note)
              end
            end

            it "splits the two booked cents without dividing by zero" do
              expect(void_service.call).to be_success
              expect(invoice.reload.credit_notes.order(:sequential_id).pluck(:total_amount_cents)).to eq([49, 49, 49, 51, 1, 1])
            end
          end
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
