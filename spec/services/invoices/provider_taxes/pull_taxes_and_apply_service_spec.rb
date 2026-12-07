# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::ProviderTaxes::PullTaxesAndApplyService do
  subject(:pull_taxes_service) { described_class.new(invoice:) }

  describe "#call" do
    let(:organization) { create(:organization) }
    let(:billing_entity) { create(:billing_entity, organization:) }
    let(:customer) { create(:customer, organization:, billing_entity:) }

    let(:invoice) do
      create(
        :invoice,
        :pending,
        :with_tax_error,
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

    let(:integration_tax) { create(:anrok_integration, organization:) }
    let(:integration_customer_tax) { create(:anrok_customer, integration: integration_tax, customer:) }
    let(:response) { instance_double(Net::HTTPOK) }
    let(:lago_client) { instance_double(LagoHttpClient::Client) }
    let(:endpoint) { "https://api.nango.dev/action/trigger" }
    let(:body) do
      path = Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/success_response_multiple_fees.json")
      json = File.read(path)

      # setting item_id based on the test example
      response = JSON.parse(json)
      response["succeededInvoices"].first["fees"].first["item_id"] = fee_subscription.id
      response["succeededInvoices"].first["fees"].last["item_id"] = fee_charge.id

      response.to_json
    end
    let(:integration_collection_mapping) do
      create(
        :netsuite_collection_mapping,
        integration: integration_tax,
        mapping_type: :fallback_item,
        settings: {external_id: "1", external_account_code: "11", external_name: ""}
      )
    end

    before do
      integration_collection_mapping
      fee_subscription
      fee_charge

      integration_customer_tax

      allow(LagoHttpClient::Client).to receive(:new)
        .with(endpoint, retries_on: [OpenSSL::SSL::SSLError])
        .and_return(lago_client)
      allow(lago_client).to receive(:post_with_response).and_return(response)
      allow(response).to receive(:body).and_return(body)
    end

    context "when invoice does not exist" do
      it "returns an error" do
        result = described_class.call(invoice: nil)

        expect(result).not_to be_success
        expect(result.error.error_code).to eq("invoice_not_found")
      end
    end

    context "when integration customer does not exist" do
      let(:integration_customer_tax) { nil }

      it "returns an error" do
        result = pull_taxes_service.call

        expect(result).not_to be_success
        expect(result.error.error_code).to eq("integration_customer_not_found")
      end
    end

    context "when invoice is not pending" do
      before do
        invoice.update(status: %i[finalized voided generating].sample)
      end

      it "does not change the invoice object" do
        expect { pull_taxes_service.call }.not_to change { invoice.reload.attributes }
      end

      it "returns result" do
        expect(pull_taxes_service.call).to be_success
      end
    end

    context "when invoice was finalized by a concurrent job" do
      before do
        allow(invoice).to receive(:reload).and_wrap_original do |method|
          method.call
          invoice.update(status: "finalized")
          invoice
        end
      end

      it "returns early without emitting webhook or activity log" do
        result = pull_taxes_service.call

        expect(result).to be_success
        expect(SendWebhookJob).not_to have_been_enqueued.with("invoice.created", anything)
      end
    end

    context "when taxes are fetched successfully" do
      it "marks the invoice as finalized" do
        expect { pull_taxes_service.call }
          .to change(invoice, :status).from("pending").to("finalized")
      end

      it "discards previous tax errors" do
        expect { pull_taxes_service.call }
          .to change(invoice.error_details.tax_error, :count).from(1).to(0)
      end

      context "with a non-recurring invoice" do
        let(:billing_entity) { create(:billing_entity, organization:, subscription_invoice_issuing_date_adjustment: "keep_anchor") }

        it "updates the issuing date and payment due date" do
          invoice.customer.update(timezone: "America/New_York")

          freeze_time do
            current_date = Time.current.in_time_zone("America/New_York").to_date

            expect { pull_taxes_service.call }
              .to change { invoice.reload.issuing_date }.to(current_date)
              .and change { invoice.reload.payment_due_date }.to(current_date)
          end
        end
      end

      context "with a snapshotted payment term" do
        it "computes the due date from the snapshot, ignoring a later customer term change" do
          invoice.update!(payment_term: {term_type: "net", days: 10}, net_payment_term: 10)
          invoice.customer.update!(payment_term: {term_type: "net", days: 3}, net_payment_term: 3)

          freeze_time do
            expect { pull_taxes_service.call }
              .to change { invoice.reload.payment_due_date }.to(Time.current.to_date + 10.days)
          end
        end
      end

      context "with a recurring invoice" do
        let(:billing_entity) { create(:billing_entity, organization:, subscription_invoice_issuing_date_adjustment:) }

        before do
          invoice.invoice_subscriptions.first.update(recurring: true)
          invoice.customer.update(timezone: "America/New_York")
        end

        context "with issuing date adjustment set to keep_anchor" do
          let(:subscription_invoice_issuing_date_adjustment) { "keep_anchor" }

          it "does not update the issuing date" do
            expect { pull_taxes_service.call }.not_to change { invoice.reload.issuing_date }
          end
        end

        context "with issuing date adjustment set to align_with_finalization_date" do
          let(:subscription_invoice_issuing_date_adjustment) { "align_with_finalization_date" }

          it "updates the issuing date and payment due date" do
            freeze_time do
              current_date = Time.current.in_time_zone("America/New_York").to_date

              expect { pull_taxes_service.call }
                .to change { invoice.reload.issuing_date }.to(current_date)
                .and change { invoice.reload.payment_due_date }.to(current_date)
            end
          end
        end
      end

      it "generates invoice number" do
        customer_slug = "#{billing_entity.document_number_prefix}-#{format("%03d", customer.sequential_id)}"
        sequential_id = customer.invoices.where.not(id: invoice.id).order(created_at: :desc).first&.sequential_id || 0

        expect { pull_taxes_service.call }
          .to change { invoice.reload.number }
          .from("#{billing_entity.document_number_prefix}-DRAFT")
          .to("#{customer_slug}-#{format("%03d", sequential_id + 1)}")
      end

      it "generates expected invoice totals" do
        result = pull_taxes_service.call

        expect(result).to be_success
        expect(result.invoice.fees.charge.count).to eq(1)
        expect(result.invoice.fees.subscription.count).to eq(1)

        expect(result.invoice.currency).to eq("EUR")
        expect(result.invoice.fees_amount_cents).to eq(3_000)

        expect(result.invoice.taxes_amount_cents).to eq(350)
        expect(result.invoice.taxes_rate.round(2)).to eq(11.67) # (0.667 * 10) + (0.333 * 15)
        expect(result.invoice.applied_taxes.count).to eq(2)

        expect(result.invoice.total_amount_cents).to eq(3_350)
      end

      context "when the invoice contains Product fees" do
        let(:fixed_product) { create(:product, :fixed, organization:) }
        let(:usage_product) { create(:product, organization:) }
        let(:fixed_rate_card) { create(:rate_card, organization:, product: fixed_product) }
        let(:usage_rate_card) { create(:rate_card, organization:, product: usage_product) }
        let(:fixed_rate) { create(:rate_card_rate, organization:, rate_card: fixed_rate_card) }
        let(:usage_rate) { create(:rate_card_rate, organization:, rate_card: usage_rate_card) }
        let(:local_tax) { create(:tax, organization:, rate: 42) }
        let(:fixed_product_fee) do
          create(
            :product_fee,
            invoice:,
            subscription:,
            rate_card_rate: fixed_rate,
            amount_cents: 2_000,
            precise_amount_cents: 2_000
          )
        end
        let(:usage_product_fee) do
          create(
            :product_fee,
            invoice:,
            subscription:,
            rate_card_rate: usage_rate,
            amount_cents: 1_000,
            precise_amount_cents: 1_000
          )
        end
        let(:fee_subscription) { fixed_product_fee }
        let(:fee_charge) { usage_product_fee }

        before do
          create(:rate_card_applied_tax, rate_card: fixed_rate_card, tax: local_tax, organization:)
          create(:rate_card_applied_tax, rate_card: usage_rate_card, tax: local_tax, organization:)
        end

        it "applies provider taxes to the Product fees and finalizes the invoice" do
          result = pull_taxes_service.call

          expect(result).to be_success
          expect(result.invoice).to be_finalized
          expect(fixed_product_fee.reload.applied_taxes.sole).to have_attributes(
            tax: nil,
            tax_code: "gst_hst",
            tax_rate: 10,
            amount_cents: 200
          )
          expect(usage_product_fee.reload.applied_taxes.sole).to have_attributes(
            tax: nil,
            tax_code: "gst_hst",
            tax_rate: 15,
            amount_cents: 150
          )
          expect(result.invoice).to have_attributes(taxes_amount_cents: 350, total_amount_cents: 3_350)
          expect(result.invoice.applied_taxes.count).to eq(2)
        end

        context "with the last billing of a terminated contract" do
          let(:contract) { create(:contract, :terminated, organization:, customer:) }
          let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:, rate_card: usage_rate_card) }

          before do
            invoice.update!(invoice_type: :contract)
            contract_rate_card.update!(next_billing_at: nil)
            create(:billing_operation, organization:, customer:, contract_rate_card:, invoice:,
              action_type: "close_metered_arrears", processed_at: Time.current)
            create(:contract_recurring_aggregation_snapshot, organization:, contract:, product: usage_product)
          end

          it "deletes the contract's recurring snapshots once the invoice is finalized" do
            expect(pull_taxes_service.call.invoice).to be_finalized
            expect(ContractRecurringAggregationSnapshot.where(contract:)).to be_empty
          end

          context "when the invoice is a draft" do
            before { invoice.update!(status: :draft) }

            it "keeps them for its refreshes" do
              pull_taxes_service.call

              expect(ContractRecurringAggregationSnapshot.where(contract:).count).to eq(1)
            end
          end
        end

        context "when the invoice bills a contract with a catalog wallet" do
          let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
          let(:invoice_status) { :draft }
          let(:invoice_total_amount_cents) { 0 }
          let(:invoice) do
            create(
              :invoice,
              :with_tax_error,
              :with_subscriptions,
              status: invoice_status,
              customer:,
              billing_entity:,
              organization:,
              subscriptions: [subscription],
              currency: "EUR",
              tax_status: "pending",
              total_amount_cents: invoice_total_amount_cents,
              issuing_date: Time.zone.at(timestamp).to_date
            )
          end
          let(:contract) { create(:contract, organization:, customer:) }
          let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:, rate_card: usage_rate_card) }
          let(:usage_product_fee) do
            create(
              :product_fee,
              invoice:,
              subscription:,
              contract:,
              contract_rate_card:,
              rate_card_rate: usage_rate,
              amount_cents: 1_000,
              precise_amount_cents: 1_000
            )
          end
          let(:wallet_attributes) { {} }

          before { create(:catalog_wallet, organization:, customer:, contract:, **wallet_attributes) }

          it "flags the contract for the clock without enqueueing a refresh" do
            expect { pull_taxes_service.call }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

            expect(invoice.reload).to have_attributes(status: "draft", total_amount_cents: 3_350) # 2_000 + 1_000 fees + 350 provider taxes
            expect(contract.reload.awaiting_wallet_refresh).to be(true)
            expect(customer.reload.awaiting_wallet_refresh).to be(false)
          end

          context "when catalog wallets are disabled" do
            let(:organization) { create(:organization, feature_flags: %w[product_catalog]) }

            it "does not flag the contract" do
              expect { pull_taxes_service.call }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

              expect(invoice.reload.total_amount_cents).to eq(3_350)
              expect(contract.reload.awaiting_wallet_refresh).to be(false)
            end
          end

          context "when the contract only has a terminated wallet" do
            let(:wallet_attributes) { {terminated_at: Time.current} }

            it "does not flag the contract" do
              expect { pull_taxes_service.call }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

              expect(contract.reload.awaiting_wallet_refresh).to be(false)
            end
          end

          context "when the taxes keep the draft total" do
            let(:invoice_total_amount_cents) { 3_350 }

            it "does not flag the contract" do
              expect { pull_taxes_service.call }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

              expect(invoice.reload.total_amount_cents).to eq(3_350)
              expect(contract.reload.awaiting_wallet_refresh).to be(false)
            end
          end

          context "when the invoice is not a draft" do
            let(:invoice_status) { :pending }

            it "finalizes the invoice without flagging the contract" do
              expect { pull_taxes_service.call }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

              expect(invoice.reload).to be_finalized
              expect(contract.reload.awaiting_wallet_refresh).to be(false)
            end
          end
        end

        context "when the invoice is a draft" do
          before { invoice.update!(status: :draft) }

          it "applies provider taxes and keeps the invoice as a draft" do
            result = pull_taxes_service.call

            expect(result).to be_success
            expect(result.invoice).to be_draft
            expect(fixed_product_fee.reload.applied_taxes.sole.tax).to be_nil
            expect(usage_product_fee.reload.applied_taxes.sole.tax).to be_nil
            expect(result.invoice).to have_attributes(taxes_amount_cents: 350, total_amount_cents: 3_350)
          end
        end
      end

      it_behaves_like "syncs invoice" do
        let(:service_call) { pull_taxes_service.call }
      end

      it "enqueues a SendWebhookJob" do
        expect do
          pull_taxes_service.call
        end.to have_enqueued_job(SendWebhookJob).with("invoice.created", Invoice)
      end

      it "produces an activity log" do
        described_class.call(invoice:)

        expect(Utils::ActivityLog).to have_produced("invoice.created").with(invoice)
      end

      it "does not enqueue invoice.ready_to_finalize" do
        expect do
          pull_taxes_service.call
        end.not_to have_enqueued_job(SendWebhookJob).with("invoice.ready_to_finalize", Invoice)
      end

      it "enqueues GenerateDocumentsJob with email false" do
        expect do
          pull_taxes_service.call
        end.to have_enqueued_job(Invoices::GenerateDocumentsJob).with(hash_including(notify: false))
      end

      context "with lago_premium", :premium do
        it "enqueues GenerateDocumentsJob with email true" do
          expect do
            pull_taxes_service.call
          end.to have_enqueued_job(Invoices::GenerateDocumentsJob).with(hash_including(notify: true))
        end

        context "when billing entity does not have right email settings" do
          before { invoice.billing_entity.update!(email_settings: []) }

          it "enqueues GenerateDocumentsJob with email false" do
            expect do
              pull_taxes_service.call
            end.to have_enqueued_job(Invoices::GenerateDocumentsJob).with(hash_including(notify: false))
          end
        end
      end

      it "creates a payment" do
        allow(Invoices::Payments::CreateService).to receive(:call_async)

        pull_taxes_service.call
        expect(Invoices::Payments::CreateService).to have_received(:call_async)
      end

      context "when the customer has an active wallet" do
        before { create(:wallet, organization:, customer:) }

        it "finalizes the invoice without flagging the customer wallets for refresh" do
          result = pull_taxes_service.call

          expect(result).to be_success
          expect(result.invoice).to be_finalized
          expect(customer.reload.awaiting_wallet_refresh).to be(false)
        end
      end

      context "with credit notes" do
        let(:credit_note) do
          create(
            :credit_note,
            customer:,
            total_amount_cents: 10,
            total_amount_currency: "EUR",
            balance_amount_cents: 10,
            balance_amount_currency: "EUR",
            credit_amount_cents: 10,
            credit_amount_currency: "EUR"
          )
        end

        before { credit_note }

        it "updates the invoice accordingly" do
          result = pull_taxes_service.call

          expect(result).to be_success
          expect(result.invoice.fees_amount_cents).to eq(3_000)
          expect(result.invoice.taxes_amount_cents).to eq(350)
          expect(result.invoice.total_amount_cents).to eq(3_340)
          expect(result.invoice.credits.count).to eq(1)

          credit = result.invoice.credits.first
          expect(credit.credit_note).to eq(credit_note)
          expect(credit.amount_cents).to eq(10)
        end

        context "when invoice type is one_off" do
          before do
            invoice.update!(invoice_type: :one_off)
          end

          it "does not apply credit note" do
            result = pull_taxes_service.call

            expect(result).to be_success
            expect(result.invoice.fees_amount_cents).to eq(3_000)
            expect(result.invoice.taxes_amount_cents).to eq(350)
            expect(result.invoice.total_amount_cents).to eq(3_350)
            expect(result.invoice.credits.count).to eq(0)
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

          before do
            invoice.update!(invoice_type: :advance_charges, voided_invoice_id: voided_invoice.id)
            allow(Integrations::Aggregator::Taxes::Invoices::CreateDraftService).to receive(:call).and_call_original
            allow(Integrations::Aggregator::Taxes::Invoices::CreateService).to receive(:call).and_call_original
          end

          it "computes the taxes without committing them and charges the payment provider without the wallet" do
            result = pull_taxes_service.call

            expect(result).to be_success
            expect(Integrations::Aggregator::Taxes::Invoices::CreateDraftService)
              .to have_received(:call).with(invoice:, fees: invoice.fees)
            expect(Integrations::Aggregator::Taxes::Invoices::CreateService).not_to have_received(:call)
            expect(result.invoice).to have_attributes(
              status: "finalized",
              prepaid_credit_amount_cents: 0,
              total_amount_cents: 3_350, # 2000 + 1000 fees + 350 provider taxes, no wallet deducted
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
              result = pull_taxes_service.call

              expect(result).to be_success
              expect(result.invoice).to have_attributes(
                status: "finalized",
                credit_notes_amount_cents: 3_350, # the whole 2000 + 1000 fees + 350 provider taxes
                total_amount_cents: 0,
                payment_status: "succeeded"
              )
              expect(credit_note.reload.balance_amount_cents).to eq(650) # 4000 - 3350
              expect(Payments::ManualCreateJob).not_to have_been_enqueued
            end
          end
        end

        context "when the invoice is not a regenerated advance_charges invoice" do
          before do
            allow(Integrations::Aggregator::Taxes::Invoices::CreateService).to receive(:call).and_call_original
          end

          it "commits the taxes, applies the wallet and charges the payment provider" do
            result = pull_taxes_service.call

            expect(result).to be_success
            expect(Integrations::Aggregator::Taxes::Invoices::CreateService)
              .to have_received(:call).with(invoice:, fees: invoice.fees)
            expect(result.invoice).to have_attributes(
              prepaid_credit_amount_cents: 500,
              total_amount_cents: 2_850, # 2000 + 1000 fees + 350 provider taxes - 500 wallet
              payment_status: "pending"
            )
            expect(WalletTransaction.where(invoice:).count).to eq(1)
            expect(Invoices::Payments::CreateJob).to have_been_enqueued
              .with(invoice:, payment_provider: :stripe, payment_method_params: {})
          end
        end
      end

      context "when status is draft" do
        before do
          invoice.update!(status: :draft)
        end

        it "marks the invoice as draft" do
          expect { pull_taxes_service.call }
            .not_to change(invoice, :status).from("draft")
        end

        it "discards previous tax errors" do
          expect { pull_taxes_service.call }
            .to change(invoice.error_details.tax_error, :count).from(1).to(0)
        end

        it "does not generate invoice number" do
          expect { pull_taxes_service.call }
            .not_to change { invoice.reload.number }
            .from("#{billing_entity.document_number_prefix}-DRAFT")
        end

        it "generates expected invoice totals" do
          result = pull_taxes_service.call

          expect(result).to be_success
          expect(result.invoice.fees.charge.count).to eq(1)
          expect(result.invoice.fees.subscription.count).to eq(1)

          expect(result.invoice.currency).to eq("EUR")
          expect(result.invoice.fees_amount_cents).to eq(3_000)

          expect(result.invoice.taxes_amount_cents).to eq(350)
          expect(result.invoice.taxes_rate.round(2)).to eq(11.67) # (0.667 * 10) + (0.333 * 15)
          expect(result.invoice.applied_taxes.count).to eq(2)

          expect(result.invoice.total_amount_cents).to eq(3_350)
        end

        it "does not enqueue a SendWebhookJob" do
          expect do
            pull_taxes_service.call
          end.not_to have_enqueued_job(SendWebhookJob).with("invoice.created", Invoice)
        end

        it "enqueues a SendWebhookJob for invoice.ready_to_finalize" do
          expect do
            pull_taxes_service.call
          end.to have_enqueued_job(SendWebhookJob).with("invoice.ready_to_finalize", Invoice)
        end

        it "produces an activity log for invoice.ready_to_finalize" do
          pull_taxes_service.call
          expect(Utils::ActivityLog).to have_produced("invoice.ready_to_finalize").with(invoice)
        end

        it "does not create a payment" do
          allow(Invoices::Payments::CreateService).to receive(:call_async)

          pull_taxes_service.call
          expect(Invoices::Payments::CreateService).not_to have_received(:call_async)
        end

        context "when the customer has an active wallet" do
          before { create(:wallet, organization:, customer:) }

          it "flags the customer wallets for refresh" do
            expect(invoice.reload.total_amount_cents).to eq(0)
            expect(customer.reload.awaiting_wallet_refresh).to be(false)

            result = pull_taxes_service.call

            expect(result).to be_success
            expect(result.invoice.total_amount_cents).to eq(3_350) # 2_000 + 1_000 fees + 350 provider taxes
            expect(customer.reload.awaiting_wallet_refresh).to be(true)
          end
        end

        context "when the customer has no active wallet" do
          before { create(:wallet, :terminated, organization:, customer:) }

          it "does not flag the customer wallets for refresh" do
            result = pull_taxes_service.call

            expect(result).to be_success
            expect(result.invoice.total_amount_cents).to eq(3_350) # 2_000 + 1_000 fees + 350 provider taxes
            expect(customer.reload.awaiting_wallet_refresh).to be(false)
          end
        end

        context "with credit notes" do
          let(:credit_note) do
            create(
              :credit_note,
              customer:,
              total_amount_cents: 10,
              total_amount_currency: "EUR",
              balance_amount_cents: 10,
              balance_amount_currency: "EUR",
              credit_amount_cents: 10,
              credit_amount_currency: "EUR"
            )
          end

          before { credit_note }

          it "does not apply credit note" do
            result = pull_taxes_service.call

            expect(result).to be_success
            expect(result.invoice.fees_amount_cents).to eq(3_000)
            expect(result.invoice.taxes_amount_cents).to eq(350)
            expect(result.invoice.total_amount_cents).to eq(3_350)
            expect(result.invoice.credits.count).to eq(0)
          end
        end
      end
    end

    context "when the invoice has a zero-amount fee" do
      let(:fee_charge) do
        create(
          :fee,
          invoice:,
          charge:,
          fee_type: :charge,
          total_aggregated_units: 100,
          amount_cents: 0,
          taxes_amount_cents: 0,
          taxes_precise_amount_cents: 0
        )
      end
      let(:body) do
        path = Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/success_response_multiple_fees.json")
        response = JSON.parse(File.read(path))

        fees = response["succeededInvoices"].first["fees"]
        fees.first["item_id"] = fee_subscription.id
        response["succeededInvoices"].first["fees"] = [fees.first]

        response.to_json
      end

      it "does not report the zero-amount fee to the tax provider" do
        pull_taxes_service.call

        expect(lago_client).to have_received(:post_with_response) do |payload, _headers|
          expect(payload[:input].first["fees"].map { |fee| fee["item_id"] }).to eq([fee_subscription.id])
        end
      end

      it "leaves the zero-amount fee untaxed and taxes the rest of the invoice" do
        result = pull_taxes_service.call

        expect(result).to be_success
        expect(fee_charge.reload.applied_taxes).to be_empty
        expect(fee_charge).to have_attributes(taxes_amount_cents: 0, taxes_rate: 0)

        expect(result.invoice.fees_amount_cents).to eq(2_000)
        expect(result.invoice.taxes_amount_cents).to eq(200)
        expect(result.invoice.taxes_rate).to eq(10.0)
        expect(result.invoice.applied_taxes.count).to eq(1)
        expect(result.invoice.total_amount_cents).to eq(2_200)
      end
    end

    context "when no fee has an amount" do
      let(:fee_subscription) do
        create(
          :fee,
          invoice:,
          subscription:,
          fee_type: :subscription,
          amount_cents: 0,
          taxes_amount_cents: 0,
          taxes_precise_amount_cents: 0
        )
      end
      let(:fee_charge) { nil }
      let(:body) do
        path = Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/success_response_multiple_fees.json")
        response = JSON.parse(File.read(path))

        fees = response["succeededInvoices"].first["fees"]
        fees.first["item_id"] = fee_subscription.id
        fees.first["amount_cents"] = 0
        fees.first["tax_amount_cents"] = 0
        fees.first["tax_breakdown"].each { |tax| tax["tax_amount"] = 0 }
        response["succeededInvoices"].first["fees"] = [fees.first]

        response.to_json
      end

      it "still reports the invoice to the tax provider" do
        pull_taxes_service.call

        expect(lago_client).to have_received(:post_with_response) do |payload, _headers|
          expect(payload[:input].first["fees"].map { |fee| fee["item_id"] }).to eq([fee_subscription.id])
        end
      end

      it "finalizes with no tax due but keeps the jurisdiction rate" do
        result = pull_taxes_service.call

        expect(result).to be_success
        expect(result.invoice).to have_attributes(
          tax_status: "succeeded",
          fees_amount_cents: 0,
          taxes_amount_cents: 0,
          total_amount_cents: 0
        )
        expect(result.invoice.taxes_rate).to eq(10.0)
        expect(result.invoice.applied_taxes.count).to eq(1)
      end

      context "when the invoice is a draft and the customer has an active wallet" do
        before do
          invoice.update!(status: :draft)
          create(:wallet, organization:, customer:)
        end

        it "does not flag the customer wallets for refresh as the total is unchanged" do
          result = pull_taxes_service.call

          expect(result).to be_success
          expect(result.invoice).to have_attributes(status: "draft", total_amount_cents: 0)
          expect(customer.reload.awaiting_wallet_refresh).to be(false)
        end
      end
    end

    context "when failed to fetch taxes" do
      let(:body) do
        path = Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/failure_response.json")
        File.read(path)
      end

      context "when one Product has no mapping and no fallback" do
        let(:integration_collection_mapping) { nil }
        let(:mapped_product) { create(:product, :fixed, organization:) }
        let(:unmapped_product) { create(:product, :fixed, organization:) }
        let(:mapped_rate_card) { create(:rate_card, organization:, product: mapped_product) }
        let(:unmapped_rate_card) { create(:rate_card, organization:, product: unmapped_product) }
        let(:mapped_rate) { create(:rate_card_rate, organization:, rate_card: mapped_rate_card) }
        let(:unmapped_rate) { create(:rate_card_rate, organization:, rate_card: unmapped_rate_card) }
        let(:fee_subscription) do
          create(:product_fee, invoice:, subscription:, rate_card_rate: mapped_rate, amount_cents: 2_000)
        end
        let(:fee_charge) do
          create(:product_fee, invoice:, subscription:, rate_card_rate: unmapped_rate, amount_cents: 1_000)
        end
        let(:body) do
          path = Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/failure_response.json")
          response = JSON.parse(File.read(path))
          response["failedInvoices"].first["validation_errors"] =
            "Request body: lineItems: productExternalId must contain at least one character"
          response.to_json
        end

        before do
          create(
            :anrok_mapping,
            integration: integration_tax,
            organization:,
            billing_entity:,
            mappable: mapped_product,
            settings: {external_id: "mapped-product"}
          )
        end

        it "fails the invoice instead of finalizing it without provider taxes" do
          result = pull_taxes_service.call

          expect(result).to be_success
          expect(invoice.reload).to have_attributes(status: "failed", tax_status: "failed")
          expect(invoice).not_to be_finalized
          expect(invoice.error_details.tax_error.sole.details).to include("tax_error" => "validationError")
          expect(fee_subscription.reload.applied_taxes).to be_empty
          expect(fee_charge.reload.applied_taxes).to be_empty
          expect(lago_client).to have_received(:post_with_response) do |payload, _headers|
            expect(payload[:input].first["fees"]).to contain_exactly(
              hash_including("item_id" => fee_subscription.id, "item_code" => "mapped-product"),
              hash_including("item_id" => fee_charge.id, "item_code" => nil)
            )
          end
        end
      end

      it "puts invoice in failed status" do
        result = pull_taxes_service.call

        expect(result).to be_success
        expect(invoice.reload.status).to eq("failed")
      end

      context "when the invoice is a draft and the customer has an active wallet" do
        before do
          invoice.update!(status: :draft)
          create(:wallet, organization:, customer:)
        end

        it "does not flag the customer wallets for refresh" do
          result = pull_taxes_service.call

          expect(result).to be_success
          expect(invoice.reload).to have_attributes(status: "draft", tax_status: "failed", total_amount_cents: 0)
          expect(customer.reload.awaiting_wallet_refresh).to be(false)
        end
      end

      it "resolves old tax error and creates new one" do
        old_error_id = invoice.reload.error_details.last.id
        pull_taxes_service.call
        expect(invoice.error_details.tax_error.last.id).not_to eql(old_error_id)
        expect(invoice.error_details.tax_error.count).to be(1)
        expect(invoice.error_details.tax_error.order(created_at: :asc).last.discarded?).to be(false)
      end

      it "does not enqueue invoice.ready_to_finalize" do
        expect do
          pull_taxes_service.call
        end.not_to have_enqueued_job(SendWebhookJob).with("invoice.ready_to_finalize", Invoice)
      end

      context "with api limit error" do
        let(:body) do
          p = Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/api_limit_response.json")
          File.read(p)
        end

        it "raises ServerContentionError so the job can retry" do
          expect { pull_taxes_service.call }.to raise_error(Integrations::Aggregator::ServerContentionError)
        end

        it "does not change the invoice status" do
          expect { pull_taxes_service.call }.to raise_error(Integrations::Aggregator::ServerContentionError)
          expect(invoice.reload.status).not_to eq("failed")
        end
      end

      context "with script error" do
        let(:invoice) do
          create(
            :invoice,
            :draft,
            :with_tax_error,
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

        let(:body) do
          p = Rails.root.join("spec/fixtures/integration_aggregator/error_script_response.json")
          File.read(p)
        end

        before do
          allow(lago_client).to receive(:post_with_response)
            .and_raise(::LagoHttpClient::HttpError.new(500, body, endpoint, response_headers: {}))
        end

        it "puts invoice in failed status" do
          result = pull_taxes_service.call

          expect(result).to be_success
          expect(invoice.reload.status).to eq("draft")
          expect(invoice.tax_status).to eq("failed")
        end

        it "resolves old tax error and creates new one" do
          old_error_id = invoice.reload.error_details.last.id

          pull_taxes_service.call

          expect(invoice.error_details.tax_error.last.id).not_to eql(old_error_id)
          expect(invoice.error_details.tax_error.count).to be(1)
          expect(invoice.error_details.tax_error.order(created_at: :asc).last.discarded?).to be(false)
          expect(invoice.error_details.tax_error.order(created_at: :asc).last.details["tax_error"])
            .to eq("action_script_failure")
          expect(invoice.error_details.tax_error.order(created_at: :asc).last.details["tax_error_message"])
            .to eq("Error starting integration 'netsuite-customer-create': {\n  \"name\": \"TRPCClientError\",\n  \"message\": \"fetch failed\"\n}")
        end

        it "enqueues a SendWebhookJob for invoice.ready_to_finalize" do
          expect do
            pull_taxes_service.call
          end.to have_enqueued_job(SendWebhookJob).with("invoice.ready_to_finalize", Invoice)
        end

        it "produces an activity log for invoice.ready_to_finalize" do
          pull_taxes_service.call
          expect(Utils::ActivityLog).to have_produced("invoice.ready_to_finalize").with(invoice)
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
        create(:invoice, :with_subscriptions, customer:, organization:, status: :open,
          currency: "EUR", subscriptions: [subscription])
      end

      before do
        invoice.update!(tax_status: :pending)
      end

      it "allows processing and triggers payment only" do
        allow(Invoices::Payments::CreateService).to receive(:call_async)

        result = pull_taxes_service.call

        expect(result).to be_success
        expect(Invoices::Payments::CreateService).to have_received(:call_async)
        expect(SendWebhookJob).not_to have_been_enqueued.with("invoice.created", anything)
      end

      it "calls Integrations::Aggregator::Taxes::Invoices::CreateDraftService" do
        allow(Integrations::Aggregator::Taxes::Invoices::CreateDraftService).to receive(:call).and_call_original
        allow(Integrations::Aggregator::Taxes::Invoices::CreateService).to receive(:call).and_call_original

        pull_taxes_service.call

        expect(Integrations::Aggregator::Taxes::Invoices::CreateDraftService).to have_received(:call).with(invoice:, fees: invoice.fees)
        expect(Integrations::Aggregator::Taxes::Invoices::CreateService).not_to have_received(:call)
      end

      context "when invoice total is zero after tax computation" do
        let(:rule) { subscription.activation_rules.payment.sole }
        let(:fee_subscription) do
          create(:fee, invoice:, subscription:, fee_type: :subscription, amount_cents: 0)
        end
        let(:fee_charge) do
          create(:fee, invoice:, charge:, fee_type: :charge, total_aggregated_units: 0, amount_cents: 0)
        end
        let(:body) do
          {
            succeededInvoices: [{
              id: invoice.id,
              issuing_date: Time.current.to_date.iso8601,
              sub_total_excluding_taxes: 0,
              taxes_amount_cents: 0,
              currency: "EUR",
              fees: [
                {item_id: fee_subscription.id, amount_cents: 0, tax_amount_cents: 0, tax_breakdown: []},
                {item_id: fee_charge.id, amount_cents: 0, tax_amount_cents: 0, tax_breakdown: []}
              ]
            }],
            failedInvoices: []
          }.to_json
        end

        it "marks the payment activation rule as satisfied" do
          pull_taxes_service.call

          expect(rule.reload).to be_satisfied
        end

        it "activates the subscription" do
          pull_taxes_service.call

          expect(subscription.reload).to be_active
        end
      end
    end
  end
end
