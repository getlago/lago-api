# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::FinalizePendingViesInvoiceService do
  subject(:finalize_service) { described_class.new(invoice:) }

  describe "#call" do
    let(:organization) { create(:organization) }
    let(:billing_entity) { create(:billing_entity, organization:) }
    let(:customer) { create(:customer, organization:, billing_entity:) }

    let(:invoice) do
      create(
        :invoice,
        :pending,
        :with_subscriptions,
        customer:,
        billing_entity:,
        organization:,
        subscriptions: [subscription],
        currency: "EUR",
        tax_status: "pending",
        issuing_date: Time.zone.at(timestamp).to_date
      )
    end

    let(:subscription) do
      create(
        :subscription,
        plan:,
        subscription_at: started_at,
        started_at:,
        created_at: started_at
      )
    end

    let(:timestamp) { Time.zone.now - 1.year }
    let(:started_at) { Time.zone.now - 2.years }
    let(:plan) { create(:plan, organization:, interval: "monthly") }
    let(:billable_metric) { create(:billable_metric, aggregation_type: "count_agg") }
    let(:charge) { create(:standard_charge, plan: subscription.plan, charge_model: "standard", billable_metric:) }

    let(:fee_subscription) do
      create(
        :fee,
        invoice:,
        subscription:,
        fee_type: :subscription,
        amount_cents: 2_000
      )
    end
    let(:fee_charge) do
      create(
        :fee,
        invoice:,
        charge:,
        fee_type: :charge,
        total_aggregated_units: 100,
        amount_cents: 1_000
      )
    end

    before do
      fee_subscription
      fee_charge
    end

    context "when invoice does not exist" do
      it "returns an error" do
        result = described_class.call(invoice: nil)

        expect(result).not_to be_success
        expect(result.error.error_code).to eq("invoice_not_found")
      end
    end

    context "when invoice is not pending" do
      before { invoice.update!(status: :finalized) }

      it "does not change the invoice" do
        expect { finalize_service.call }.not_to change { invoice.reload.attributes }
      end

      it "returns success" do
        expect(finalize_service.call).to be_success
      end
    end

    context "when invoice tax_status is not pending" do
      before { invoice.update!(tax_status: "succeeded") }

      it "does not change the invoice" do
        expect { finalize_service.call }.not_to change { invoice.reload.attributes }
      end

      it "returns success" do
        expect(finalize_service.call).to be_success
      end
    end

    context "when customer has tax provider" do
      let(:integration) { create(:anrok_integration, organization:) }
      let(:integration_customer) { create(:anrok_customer, integration:, customer:) }

      before { integration_customer }

      it "does not change the invoice" do
        expect { finalize_service.call }
          .to not_change { invoice.reload.attributes }
          .and not_have_enqueued_job(Invoices::ProviderTaxes::PullTaxesAndApplyJob)
      end

      it "returns success" do
        expect(finalize_service.call).to be_success
      end
    end

    context "when VIES check is still in progress" do
      let(:billing_entity) { create(:billing_entity, organization:, eu_tax_management: true) }
      let(:pending_vies_check) { create(:pending_vies_check, customer:) }

      before { pending_vies_check }

      it "does not change the invoice" do
        expect { finalize_service.call }.not_to change { invoice.reload.attributes }
      end

      it "returns success" do
        expect(finalize_service.call).to be_success
      end
    end

    context "when invoice is finalized successfully" do
      it "changes status from pending to finalized" do
        expect { finalize_service.call }
          .to change { invoice.reload.status }.from("pending").to("finalized")
      end

      it "sets tax_status to succeeded" do
        expect { finalize_service.call }
          .to change { invoice.reload.tax_status }.from("pending").to("succeeded")
      end

      it "computes invoice amounts" do
        finalize_service.call

        invoice.reload
        expect(invoice.fees_amount_cents).to eq(3_000)
        expect(invoice.total_amount_cents).to be_positive
      end

      it "applies invoice custom sections" do
        allow(Invoices::ApplyInvoiceCustomSectionsService).to receive(:call)

        finalize_service.call

        expect(Invoices::ApplyInvoiceCustomSectionsService).to have_received(:call).with(invoice:)
      end

      it "sets payment_status to pending when total is positive" do
        finalize_service.call

        expect(invoice.reload.payment_status).to eq("pending")
      end

      it "enqueues Invoices::GenerateDocumentsJob" do
        expect { finalize_service.call }
          .to have_enqueued_job(Invoices::GenerateDocumentsJob).with(invoice:, notify: false)
      end

      it "calls Invoices::Payments::CreateService" do
        allow(Invoices::Payments::CreateService).to receive(:call_async)

        finalize_service.call

        expect(Invoices::Payments::CreateService).to have_received(:call_async).with(invoice:, payment_method_params: {})
      end

      it "returns the invoice in result" do
        result = finalize_service.call

        expect(result).to be_success
        expect(result.invoice).to eq(invoice)
      end

      it_behaves_like "publishes a finalized invoice", webhook: "invoice.created", after_commit: true, log_after_commit: false, order: :payment_last, before_commit: [] do
        let(:publish_call) { finalize_service.call }
      end

      context "when the service runs in an outer transaction" do
        before { allow(Invoices::Payments::CreateService).to receive(:call_async) }

        it "sends the log and requests the payment after the commit" do
          result = nil

          ApplicationRecord.transaction do
            result = finalize_service.call

            expect(Utils::ActivityLog).not_to have_produced("invoice.created")
            expect(Invoices::Payments::CreateService).not_to have_received(:call_async)
          end

          expect(Utils::ActivityLog).to have_produced("invoice.created").with(result.invoice)
          expect(Invoices::Payments::CreateService).to have_received(:call_async).once
        end
      end

      context "with lago_premium", :premium do
        it "enqueues Invoices::GenerateDocumentsJob with email true" do
          expect { finalize_service.call }
            .to have_enqueued_job(Invoices::GenerateDocumentsJob).with(invoice:, notify: true)
        end

        context "when the billing entity does not send finalized invoices by email" do
          let(:billing_entity) { create(:billing_entity, organization:, email_settings: ["credit_note.created"]) }

          it "enqueues Invoices::GenerateDocumentsJob with email false" do
            expect { finalize_service.call }
              .to have_enqueued_job(Invoices::GenerateDocumentsJob).with(invoice:, notify: false)
          end
        end
      end

      context "with a contract wallet" do
        let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
        let(:customer) { create(:customer, organization:, billing_entity:, currency: "EUR") }
        let(:contract) { create(:contract, organization:, customer:) }
        let(:fee_subscription) { create_contract_fee(2_000) }
        let(:fee_charge) { create_contract_fee(1_000) }
        let(:wallet) { create(:catalog_wallet, organization:, customer:, contract:, currency: "EUR", balance_cents: 2_500) }

        def create_contract_fee(amount)
          rate = create(:rate_card_rate, organization:, rate_card: create(:rate_card, organization:))
          contract_rate_card = create(:contract_rate_card, organization:, contract:, rate_card: rate.rate_card)
          create(:product_fee, invoice:, subscription: nil, contract:, contract_rate_card:, rate_card_rate: rate,
            amount_cents: amount, precise_amount_cents: amount, amount_currency: "EUR", properties: {"from_datetime" => started_at.iso8601})
        end

        before do
          invoice.update!(invoice_type: :contract)
          create(:catalog_wallet_transaction, organization:, catalog_wallet: wallet, credit_amount_cents: 2_500)
        end

        context "with a wallet taxed on purchase" do
          let(:catalog_plan) { create(:catalog_plan, organization:, currency: "EUR") }
          let(:contract) { create(:contract, organization:, customer:, catalog_plan:) }
          let(:wallet) do
            create(:catalog_wallet, organization:, customer:, contract:, currency: "EUR", balance_cents: 2_500, tax_application: "tax_on_purchase")
          end

          context "when resuming a pending invoice" do
            before do
              allow(invoice).to receive(:lock!).and_call_original
              allow(Credits::ApplyWalletsService).to receive(:call!).and_call_original
            end

            it "locks the invoice before applying the before-tax payment" do
              finalize_service.call

              expect(invoice).to have_received(:lock!).ordered
              expect(Credits::ApplyWalletsService).to have_received(:call!).with(invoice:, before_tax: true).ordered
            end
          end

          it "loads the contract's tax sources once for all fees after VIES" do
            create(:plan_applied_tax, organization:, plan: nil, catalog_plan:, tax: create(:tax, organization:, rate: 20))
            4.times { create_contract_fee(100) }

            queries = ActiveRecord::Base.uncached { capture_sql { finalize_service.call } }

            expect(invoice.reload.taxes_amount_cents).to eq(180) # (2,000 + 1,000 + 4 * 100 - 2,500) * 20%
            %w[fees_taxes rate_card_rates rate_cards_taxes plans_taxes billing_entities_taxes].each do |table|
              reads = queries.grep(/SELECT .* FROM "#{table}"/)
              expect(reads.size).to be <= 1, "expected at most one read of #{table}, got #{reads.size}"
            end
          end

          it "taxes only the amount left after the wallet payment" do
            create(:customer_applied_tax, customer:, tax: create(:tax, organization:, rate: 20))

            expect(finalize_service.call.invoice).to have_attributes(taxes_amount_cents: 100, total_amount_cents: 500 + 100)
            expect(fee_subscription.reload.taxes_amount_cents).to be_zero
            expect(fee_charge.reload.applied_taxes.sole.amount_cents).to eq(100) # 20% of the remaining 500
          end

          it "spends at finalization and ignores a second worker holding a stale invoice" do
            stale = Invoice.find(invoice.id)
            expect { finalize_service.call }.to have_enqueued_job(SendWebhookJob).with("invoice.created", invoice).once
            expect(invoice.reload).to have_attributes(status: "finalized", prepaid_credit_before_tax_amount_cents: 2_500,
              prepaid_credit_amount_cents: 0, total_amount_cents: 500)
            number = invoice.number

            expect { described_class.call!(invoice: stale) }.not_to change(CatalogWalletTransaction.outbound, :count)
            expect(invoice.reload.number).to eq(number)
            expect(SendWebhookJob).to have_been_enqueued.with("invoice.created", invoice).once
            expect(wallet.transactions.outbound.count).to eq(1)
          end
        end

        it "pays the invoice from the contract wallet once the VIES check is done" do
          finalize_service.call

          expect(invoice.reload).to have_attributes(
            status: "finalized", prepaid_credit_after_tax_amount_cents: 2_500,
            total_amount_cents: 2_000 + 1_000 - 2_500 # both fees, no tax, minus the wallet
          )
          expect(wallet.reload.balance_cents).to eq(0)
        end
      end

      context "when total_amount_cents is zero" do
        let(:fee_subscription) do
          create(:fee, invoice:, subscription:, fee_type: :subscription, amount_cents: 0)
        end
        let(:fee_charge) { nil }

        it "sets payment_status to succeeded" do
          finalize_service.call

          expect(invoice.reload.payment_status).to eq("succeeded")
        end

        context "when the customer skips zero amount invoices" do
          let(:customer) { create(:customer, organization:, billing_entity:, finalize_zero_amount_invoice: "skip") }

          before { allow(Invoices::Payments::CreateService).to receive(:call_async) }

          it "closes the invoice, enqueues no webhook and no documents job, sends no activity log, and requests no payment" do
            result = finalize_service.call

            expect(result.invoice).to be_closed
            expect(SendWebhookJob).not_to have_been_enqueued
            expect(Utils::ActivityLog).not_to have_produced("invoice.created").with(result.invoice)
            expect(Invoices::GenerateDocumentsJob).not_to have_been_enqueued
            expect(Invoices::Payments::CreateService).not_to have_received(:call_async)
          end
        end
      end

      context "when the customer has a payment provider and a wallet" do
        let(:customer) { create(:customer, organization:, billing_entity:, payment_provider: "stripe") }
        let(:wallet) do
          create(:wallet, :with_inbound_transaction, organization:, customer:, balance_cents: 500, credits_balance: 5.0)
        end

        before { wallet }

        context "when the invoice is a regenerated advance_charges invoice" do
          let(:voided_invoice) do
            create(:invoice, :voided, organization:, customer:, billing_entity:, invoice_type: :advance_charges)
          end

          before { invoice.update!(invoice_type: :advance_charges, voided_invoice_id: voided_invoice.id) }

          it "charges the payment provider without applying the wallet" do
            result = finalize_service.call

            expect(result).to be_success
            expect(result.invoice).to have_attributes(
              status: "finalized",
              prepaid_credit_amount_cents: 0,
              total_amount_cents: 3_000, # 2000 + 1000 fees, no tax, no wallet deducted
              payment_status: "pending"
            )
            expect(WalletTransaction.where(invoice:)).to be_empty
            expect(wallet.reload.balance_cents).to eq(500)
            expect(Invoices::Payments::CreateJob).to have_been_enqueued
              .with(invoice:, payment_provider: :stripe, payment_method_params: {})
            expect(Payments::ManualCreateJob).not_to have_been_enqueued
          end

          context "when credit-note credit covers the whole total" do
            let(:credit_note) do
              create(:credit_note, organization:, customer:, invoice: voided_invoice,
                credit_amount_cents: 4_000, balance_amount_cents: 4_000)
            end

            before { credit_note }

            it "settles the invoice with the credit note" do
              result = finalize_service.call

              expect(result).to be_success
              expect(result.invoice).to have_attributes(
                status: "finalized",
                credit_notes_amount_cents: 3_000, # the whole 2000 + 1000 fees, no tax
                total_amount_cents: 0,
                payment_status: "succeeded"
              )
              expect(credit_note.reload.balance_amount_cents).to eq(1_000) # 4000 - 3000
              expect(Payments::ManualCreateJob).not_to have_been_enqueued
            end
          end
        end

        context "when the invoice is not a regenerated advance_charges invoice" do
          it "applies the wallet and charges the payment provider" do
            result = finalize_service.call

            expect(result).to be_success
            expect(result.invoice).to have_attributes(
              prepaid_credit_amount_cents: 500,
              total_amount_cents: 2_500, # 2000 + 1000 fees, no tax, - 500 wallet
              payment_status: "pending"
            )
            expect(WalletTransaction.where(invoice:).count).to eq(1)
            expect(Invoices::Payments::CreateJob).to have_been_enqueued
              .with(invoice:, payment_provider: :stripe, payment_method_params: {})
          end
        end
      end
    end

    context "with issuing_date handling" do
      let(:original_issuing_date) { invoice.issuing_date }

      context "with a contract renewal that keeps its anchor" do
        let(:customer) { create(:customer, organization:, billing_entity:, subscription_invoice_issuing_date_adjustment: "keep_anchor") }
        let(:invoice) do
          create(:invoice, :pending, customer:, billing_entity:, organization:, invoice_type: :contract,
            tax_status: :pending, issuing_date: Date.new(2026, 2, 1), created_at: Time.utc(2026, 2, 1))
        end
        let(:contract) { create(:contract, organization:, customer:) }
        let(:fee_subscription) { create(:product_fee, invoice:, subscription: nil) }
        let(:fee_charge) { nil }

        before do
          create(:billing_operation, organization:, invoice:, reason: :periodic_continuation, billing_at: invoice.created_at,
            contract_rate_card: create(:contract_rate_card, organization:, contract:))
        end

        it "keeps the issuing date when VIES clears later" do
          travel_to(Time.utc(2026, 2, 4)) { described_class.call!(invoice:) }

          expect(invoice.reload).to have_attributes(status: "finalized", issuing_date: Date.new(2026, 2, 1))
        end
      end

      context "when recurring invoice with keep_anchor adjustment" do
        before do
          # rubocop:disable Rails/SkipsModelValidations
          invoice.invoice_subscriptions.update_all(recurring: true)
          # rubocop:enable Rails/SkipsModelValidations
          customer.update!(subscription_invoice_issuing_date_adjustment: "keep_anchor")
        end

        it "keeps the original issuing_date" do
          finalize_service.call

          expect(invoice.reload.issuing_date).to eq(original_issuing_date)
        end
      end

      context "when not keeping anchor" do
        before do
          # rubocop:disable Rails/SkipsModelValidations
          invoice.invoice_subscriptions.update_all(recurring: false)
          # rubocop:enable Rails/SkipsModelValidations
        end

        it "updates issuing_date to current date" do
          freeze_time do
            finalize_service.call

            expect(invoice.reload.issuing_date).to eq(Time.current.to_date)
          end
        end
      end
    end

    context "with payment_due_date" do
      before do
        invoice.update!(payment_term: {term_type: "net", days: 30}, net_payment_term: 30)
      end

      it "sets payment_due_date from the invoice's snapshotted payment term" do
        freeze_time do
          finalize_service.call

          expect(invoice.reload.payment_due_date).to eq(Time.current.to_date + 30.days)
        end
      end

      it "ignores a customer term changed after the snapshot" do
        customer.update!(payment_term: {term_type: "net", days: 5}, net_payment_term: 5)

        freeze_time do
          finalize_service.call

          expect(invoice.reload.payment_due_date).to eq(Time.current.to_date + 30.days)
        end
      end

      context "when the invoice is pre-feature (no jsonb snapshot)" do
        before do
          invoice.update!(payment_term: nil, net_payment_term: 30)
        end

        it "derives the due date from the invoice's integer alias" do
          freeze_time do
            finalize_service.call

            expect(invoice.reload.payment_due_date).to eq(Time.current.to_date + 30.days)
          end
        end
      end
    end

    context "when invoice is one-off" do
      let(:add_on) { create(:add_on, organization:, amount_cents: 5000) }

      let(:invoice) do
        create(
          :invoice,
          :pending,
          customer:,
          billing_entity:,
          organization:,
          invoice_type: :one_off,
          currency: "EUR",
          tax_status: "pending",
          issuing_date: Time.zone.at(timestamp).to_date
        )
      end

      let(:fee_subscription) { nil }
      let(:fee_charge) { nil }

      let(:fee_add_on) do
        create(
          :fee,
          invoice:,
          add_on:,
          fee_type: :add_on,
          invoiceable: add_on,
          amount_cents: 5000
        )
      end

      before do
        fee_add_on
      end

      it "changes status from pending to finalized" do
        expect { finalize_service.call }
          .to change { invoice.reload.status }.from("pending").to("finalized")
      end

      it_behaves_like "publishes a finalized invoice", webhook: "invoice.one_off_created", after_commit: true, log_after_commit: false, order: :payment_last, before_commit: [] do
        let(:publish_call) { finalize_service.call }
      end

      it "does not apply credit note credits" do
        finalize_service.call

        expect(invoice.reload.credits.credit_note_kind).to be_empty
      end

      it "does not apply prepaid credits" do
        finalize_service.call

        expect(invoice.reload.wallet_transactions).to be_empty
      end

      context "when invoice has a stored payment method" do
        let(:payment_method) { create(:payment_method, customer:) }

        let(:invoice) do
          create(
            :invoice,
            :pending,
            customer:,
            billing_entity:,
            organization:,
            invoice_type: :one_off,
            currency: "EUR",
            tax_status: "pending",
            issuing_date: Time.zone.at(timestamp).to_date,
            payment_method:
          )
        end

        it "passes payment_method_params to CreateService" do
          allow(Invoices::Payments::CreateService).to receive(:call_async)

          finalize_service.call

          expect(Invoices::Payments::CreateService).to have_received(:call_async)
            .with(invoice:, payment_method_params: {payment_method_id: payment_method.id})
        end
      end

      context "when invoice has skip_automatic_payment set" do
        let(:invoice) do
          create(
            :invoice,
            :pending,
            customer:,
            billing_entity:,
            organization:,
            invoice_type: :one_off,
            currency: "EUR",
            tax_status: "pending",
            issuing_date: Time.zone.at(timestamp).to_date,
            skip_automatic_payment: true
          )
        end

        it "does not create a payment" do
          allow(Invoices::Payments::CreateService).to receive(:call_async)

          finalize_service.call

          expect(Invoices::Payments::CreateService).not_to have_received(:call_async)
        end
      end
    end

    context "when invoice is pay-in-advance fixed charges" do
      let(:add_on) { create(:add_on, organization:) }
      let(:fixed_charge) { create(:fixed_charge, :pay_in_advance, plan:, add_on:, units: 10, properties: {amount: "10"}) }

      let(:invoice) do
        create(
          :invoice,
          :pending,
          customer:,
          billing_entity:,
          organization:,
          currency: "EUR",
          tax_status: "pending",
          issuing_date: Time.zone.at(timestamp).to_date
        )
      end

      let(:invoice_subscription) do
        create(
          :invoice_subscription,
          :boundaries,
          invoice:,
          subscription:,
          invoicing_reason: :in_advance_charge
        )
      end

      # Override outer let blocks to prevent creating subscription/charge fees
      let(:fee_subscription) { nil }
      let(:fee_charge) { nil }

      let(:fee_fixed_charge) do
        create(
          :fee,
          invoice:,
          subscription:,
          fixed_charge:,
          invoiceable: fixed_charge,
          fee_type: :fixed_charge,
          pay_in_advance: true,
          amount_cents: 10_000,
          units: 10
        )
      end

      before do
        invoice_subscription
        fee_fixed_charge
      end

      it "changes status from pending to finalized" do
        expect { finalize_service.call }
          .to change { invoice.reload.status }.from("pending").to("finalized")
      end

      it "sets tax_status to succeeded" do
        expect { finalize_service.call }
          .to change { invoice.reload.tax_status }.from("pending").to("succeeded")
      end

      it "computes invoice amounts correctly" do
        finalize_service.call

        invoice.reload
        expect(invoice.fees_amount_cents).to eq(10_000)
        expect(invoice.total_amount_cents).to be_positive
      end

      it "enqueues SendWebhookJob" do
        expect { finalize_service.call }
          .to have_enqueued_job(SendWebhookJob).with("invoice.created", invoice)
      end

      it "calls Invoices::Payments::CreateService" do
        allow(Invoices::Payments::CreateService).to receive(:call_async)

        finalize_service.call

        expect(Invoices::Payments::CreateService).to have_received(:call_async).with(invoice:, payment_method_params: {})
      end

      it "updates issuing_date to current date (not keeping anchor for non-recurring)" do
        freeze_time do
          finalize_service.call

          expect(invoice.reload.issuing_date).to eq(Time.current.to_date)
        end
      end

      context "with credit note credits available" do
        let(:credit_note) do
          create(
            :credit_note,
            customer:,
            balance_amount_cents: 500,
            credit_amount_cents: 500,
            status: :finalized,
            credit_status: :available
          )
        end

        before { credit_note }

        it "applies credit note credits to the invoice" do
          finalize_service.call

          invoice.reload
          expect(invoice.credits.credit_note_kind.first.credit_note).to eq(credit_note)
          expect(invoice.credit_notes_amount_cents).to eq(500)
        end
      end

      context "with active wallet" do
        let(:wallet) { create(:wallet, :with_inbound_transaction, customer:, balance_cents: 1000, credits_balance: 10.0) }

        before { wallet }

        it "applies prepaid credits to the invoice" do
          finalize_service.call

          invoice.reload
          expect(invoice.wallet_transactions.first.wallet).to eq(wallet)
          expect(invoice.prepaid_credit_amount_cents).to eq(1000)
        end
      end
    end

    context "when invoice is subscription_gated" do
      let(:subscription) do
        create(:subscription, :incomplete, :with_activation_rules,
          activation_rules_config: [{type: :payment, timeout_hours: 48, status: :pending}],
          customer:, organization:)
      end
      let(:invoice) do
        create(
          :invoice,
          :with_subscriptions,
          customer:,
          organization:,
          billing_entity:,
          status: :open,
          tax_status: :pending,
          currency: "EUR",
          subscriptions: [subscription]
        )
      end

      it "allows processing and triggers payment only" do
        allow(Invoices::Payments::CreateService).to receive(:call_async)

        finalize_service.call

        expect(Invoices::Payments::CreateService).to have_received(:call_async)
        expect(SendWebhookJob).not_to have_been_enqueued.with("invoice.created", anything)
      end

      context "when a wallet covers the whole amount" do
        let(:rule) { subscription.activation_rules.payment.sole }
        let(:wallet) do
          create(:wallet, :with_inbound_transaction, organization:, customer:, balance_cents: 5_000, credits_balance: 50.0)
        end

        before { wallet }

        it "activates the subscription and finalizes the invoice" do
          result = finalize_service.call

          expect(result).to be_success
          expect(result.invoice.reload).to have_attributes(
            status: "finalized",
            payment_status: "succeeded",
            prepaid_credit_amount_cents: 3_000, # 2_000 + 1_000 fees, no tax
            total_amount_cents: 0 # 3_000 - 3_000
          )
          expect(wallet.reload.balance_cents).to eq(2_000) # 5_000 - 3_000
          expect(rule.reload).to be_satisfied
          expect(subscription.reload).to be_active
          expect(SendWebhookJob).to have_been_enqueued.with("invoice.created", result.invoice)
        end
      end

      context "when invoice total is zero after tax computation" do
        let(:rule) { subscription.activation_rules.payment.sole }
        let(:fee_subscription) do
          create(:fee, invoice:, subscription:, fee_type: :subscription, amount_cents: 0)
        end
        let(:fee_charge) do
          create(:fee, invoice:, charge:, fee_type: :charge, total_aggregated_units: 0, amount_cents: 0)
        end

        it "marks the payment activation rule as satisfied" do
          finalize_service.call

          expect(rule.reload).to be_satisfied
        end

        it "activates the subscription" do
          finalize_service.call

          expect(subscription.reload).to be_active
        end

        context "when the activation fails" do
          let(:failed_result) { Subscriptions::ActivateService::Result.new.service_failure!(code: "boom", message: "boom") }

          before { allow(Subscriptions::ActivateService).to receive(:call).and_return(failed_result) }

          it "raises the failure and rolls back the rule and the invoice" do
            expect { finalize_service.call }.to raise_error(BaseService::ServiceFailure, "boom: boom")

            expect(rule.reload).to be_pending
            expect(subscription.reload).to be_incomplete
            expect(invoice.reload).to have_attributes(status: "open", tax_status: "pending", payment_status: "pending")
          end
        end

        context "when the invoice has other subscriptions that are not gated" do
          let(:active_subscription) { create(:subscription, customer:, organization:, plan:) }
          let(:other_active_subscription) { create(:subscription, customer:, organization:, plan:) }
          # The association has no order, so an ungated subscription is added on each side of the gated one.
          let(:invoice) do
            create(:invoice, :with_subscriptions, customer:, organization:, billing_entity:, tax_status: :pending, status: :open,
              currency: "EUR", subscriptions: [active_subscription, subscription, other_active_subscription])
          end

          it "activates the gated subscription" do
            result = finalize_service.call

            expect(result).to be_success
            expect(rule.reload).to be_satisfied
            expect(subscription.reload).to be_active
          end
        end

        context "when the rule expires right after the gating check" do
          before do
            allow(invoice).to receive(:subscription_payment_gated?).and_wrap_original do |method|
              method.call.tap { rule.expired! }
            end
          end

          # Current behaviour: the subscription is left as it is and the invoice is still finalized.
          it "does not activate the subscription" do
            result = finalize_service.call

            expect(result).to be_success
            expect(result.invoice.reload).to be_finalized
            expect(rule.reload).to be_expired
            expect(subscription.reload).to be_incomplete
          end
        end
      end
    end

    context "when invoice is a credit purchase waiting for taxes" do
      let(:customer) do
        create(:customer, :with_stripe_payment_provider, organization:, billing_entity:, currency: "EUR")
      end
      let(:contract) { create(:contract, organization:, customer:) }
      let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, contract:, tax_application: "tax_on_purchase") }
      let(:invoice_status) { :open }
      let(:tax_status) { :pending }
      let(:invoice) do
        create(
          :invoice,
          :credit_purchase,
          customer:,
          organization:,
          billing_entity:,
          status: invoice_status,
          currency: "EUR",
          tax_status:,
          issuing_date: Date.new(2026, 11, 28),
          fees_amount_cents: 8_000,
          sub_total_excluding_taxes_amount_cents: 8_000,
          sub_total_including_taxes_amount_cents: 8_000,
          total_amount_cents: 8_000
        )
      end
      let(:wallet_transaction) do
        create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet:, purchase_amount_cents: 8_000, invoice:)
      end
      let(:fee_subscription) { nil }
      let(:fee_charge) { nil }
      let(:purchase_fee) do
        create(
          :credit_purchase_fee,
          invoice:,
          organization:,
          billing_entity:,
          wallet_transaction:,
          amount_cents: 8_000,
          precise_amount_cents: 8_000
        )
      end
      let(:reverse_charge_tax) { create(:tax, organization:, code: "lago_eu_reverse_charge", rate: 0) }
      let(:section) { create(:invoice_custom_section, organization:) }
      let(:credit_note) do
        create(
          :credit_note,
          customer:,
          balance_amount_cents: 500,
          credit_amount_cents: 500,
          status: :finalized,
          credit_status: :available
        )
      end
      let(:v1_wallet) { create(:wallet, :with_inbound_transaction, customer:, balance_cents: 1_000, credits_balance: 10.0) }

      before do
        purchase_fee
        create(:customer_applied_invoice_custom_section, organization:, billing_entity:, customer:, invoice_custom_section: section)
        create(:applied_invoice_custom_section, invoice:, code: section.code, name: section.name)
        create(:customer_applied_tax, customer:, tax: reverse_charge_tax, organization:)
        credit_note
        v1_wallet
      end

      shared_examples "a credit purchase taxed after the VIES check" do |taxes_amount_cents, total_amount_cents|
        it "applies the customer's new taxes, re-dates the invoice and keeps it open" do
          travel_to(Time.utc(2026, 11, 29, 12)) do
            expect(finalize_service.call).to be_success
          end

          expect(invoice.reload).to have_attributes(
            status: "open",
            tax_status: "succeeded",
            payment_status: "pending",
            issuing_date: Date.new(2026, 11, 29),
            fees_amount_cents: 8_000,
            taxes_amount_cents:,
            total_amount_cents:
          )
          expect(purchase_fee.reload.taxes_amount_cents).to eq(taxes_amount_cents)
        end

        it "applies no credit note credit or prepaid credit" do
          finalize_service.call

          invoice.reload
          expect(invoice.credits).to be_empty
          expect(invoice.wallet_transactions).to be_empty
          expect(invoice).to have_attributes(credit_notes_amount_cents: 0, prepaid_credit_amount_cents: 0)
          expect(credit_note.reload.balance_amount_cents).to eq(500)
          expect(v1_wallet.reload.balance_cents).to eq(1_000)
        end

        it "keeps the custom sections applied at build" do
          expect { finalize_service.call }.not_to change { invoice.applied_invoice_custom_sections.count }.from(1)
        end

        it "requests one payment with no wait" do
          expect { finalize_service.call }
            .to have_enqueued_job(Invoices::Payments::CreateJob).exactly(:once).at(:no_wait)

          expect(Invoices::Payments::CreateJob)
            .to have_been_enqueued.with(invoice:, payment_provider: :stripe, payment_method_params: {})
        end

        it "sends no webhook and generates no document" do
          expect { finalize_service.call }
            .to not_have_enqueued_job(SendWebhookJob)
            .and not_have_enqueued_job(Invoices::GenerateDocumentsJob)
        end

        it "leaves the finalization to the payment" do
          expect { finalize_service.call }.not_to have_enqueued_job(Invoices::FinalizeCreditPurchaseJob)
        end
      end

      context "when the invoice is finalized before its payment" do
        let(:wallet_transaction) do
          create(
            :catalog_wallet_transaction,
            :pending,
            organization:,
            catalog_wallet:,
            purchase_amount_cents: 8_000,
            invoice:,
            invoice_requires_successful_payment: false
          )
        end

        it "applies the customer's new taxes and keeps the invoice open with a pending entry" do
          expect(finalize_service.call).to be_success

          expect(invoice.reload).to have_attributes(status: "open", tax_status: "succeeded", total_amount_cents: 8_000)
          expect(wallet_transaction.reload).to be_pending
        end

        it "finalizes the purchase in a job once the taxes commit" do
          expect { finalize_service.call }
            .to have_enqueued_job_after_commit(Invoices::FinalizeCreditPurchaseJob).with(invoice).exactly(:once)
        end

        it "leaves the entry pending once the job finalizes the invoice" do
          perform_enqueued_jobs(only: Invoices::FinalizeCreditPurchaseJob) { finalize_service.call }

          expect(invoice.reload).to have_attributes(status: "finalized", payment_status: "pending", total_amount_cents: 8_000)
          expect(wallet_transaction.reload).to be_pending
          expect(catalog_wallet.reload.balance_cents).to eq(0)
        end

        it "requests no payment and sends no webhook" do
          expect { finalize_service.call }
            .to not_have_enqueued_job(Invoices::Payments::CreateJob)
            .and not_have_enqueued_job(SendWebhookJob)
            .and not_have_enqueued_job(Integrations::Aggregator::Invoices::CreateJob)
        end
      end

      context "when the wallet has no tax" do
        it_behaves_like "a credit purchase taxed after the VIES check", 0, 8_000

        it "applies the customer's reverse charge tax" do
          finalize_service.call

          expect(invoice.reload.applied_taxes.map(&:tax_code)).to eq(["lago_eu_reverse_charge"])
        end
      end

      context "when the wallet has a tax" do
        let(:tax) { create(:tax, organization:, rate: 20) }

        before { create(:catalog_wallet_applied_tax, catalog_wallet:, tax:, organization:) }

        # 8_000 * 20 / 100 = 1_600 of tax, 8_000 + 1_600 = 9_600 in total
        it_behaves_like "a credit purchase taxed after the VIES check", 1_600, 9_600
      end

      shared_examples "a purchase left unchanged" do
        it "changes nothing" do
          expect { finalize_service.call }
            .to not_change { invoice.reload.attributes }
            .and not_change(ErrorDetail, :count)
            .and not_change { purchase_fee.reload.taxes_amount_cents }
            .and not_have_enqueued_job(Invoices::Payments::CreateJob)
        end
      end

      context "when the purchase is closed" do
        let(:invoice_status) { :closed }

        it_behaves_like "a purchase left unchanged"
      end

      context "when the purchase taxes already succeeded" do
        let(:tax_status) { :succeeded }

        it_behaves_like "a purchase left unchanged"
      end

      context "when the customer is linked to a tax provider" do
        let(:integration) { create(:anrok_integration, organization:) }

        before { create(:anrok_customer, integration:, customer:) }

        it "hands the purchase to the provider tax job" do
          expect { finalize_service.call }
            .to not_change { invoice.reload.attributes }
            .and have_enqueued_job(Invoices::ProviderTaxes::PullTaxesAndApplyJob).with(invoice:)
            .and not_have_enqueued_job(Invoices::Payments::CreateJob)
        end
      end
    end
  end
end
