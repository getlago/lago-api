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
    let(:endpoint) { nango_action_endpoint }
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

      stub_nango_action(status: 200, body:)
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

      it "enqueues no contract snapshot cleanup for a subscription invoice" do
        described_class.call(invoice:)

        expect(RecurringAggregationSnapshots::DeleteInvoiceTerminatedContractsJob).not_to have_been_enqueued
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

        it "sets the issuing date of the finalization when the tax request crosses customer-local midnight" do
          invoice.customer.update!(timezone: "America/New_York")
          travel_to(Time.utc(2026, 12, 9, 4, 59, 59))
          stub_nango_action(lambda { |_request|
            travel 2.seconds
            {status: 200, body:}
          })

          pull_taxes_service.call

          expect(invoice.reload).to have_attributes(status: "finalized", issuing_date: Date.new(2026, 12, 9))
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

        context "when a contract is finalized before the projected date" do
          let(:invoice) do
            create(:invoice, :pending, customer:, billing_entity:, organization:, invoice_type: :contract,
              tax_status: :pending, issuing_date: Date.new(2026, 12, 10), expected_finalization_date: Date.new(2026, 12, 10),
              payment_term: {term_type: "net", days: 30}, net_payment_term: 30, payment_due_date: Date.new(2027, 1, 9))
          end

          around { |example| travel_to(Time.utc(2026, 12, 8, 12)) { example.run } }

          it "sends Anrok the final issue and tax dates" do
            described_class.call!(invoice:)

            expect(nango_action_payloads.sole.dig("input", 0)).to include("issuing_date" => "2026-12-08", "tax_date" => "2026-12-08")
            expect(invoice.reload).to have_attributes(
              status: "finalized", issuing_date: Date.new(2026, 12, 8), payment_due_date: Date.new(2027, 1, 7) # Dec 8 + net 30
            )
          end

          context "when the tax request crosses customer-local midnight" do
            let(:customer) { create(:customer, organization:, billing_entity:, timezone: "America/New_York") }
            let(:correction) { {status: 200, body:} }
            let(:original_body) do
              response = JSON.parse(body)
              original = response["succeededInvoices"].sole
              original["id"] = "original"
              original["fees"].first["tax_amount_cents"] = 100
              original["fees"].first["tax_breakdown"].sole.merge!("rate" => "0.05", "tax_amount" => 100)
              response.to_json
            end

            before do
              travel_to(Time.utc(2026, 12, 9, 4, 59, 59))
              stub_nango_action(lambda { |_request|
                travel 2.seconds
                {status: 200, body: original_body}
              }, correction)
            end

            it "updates the same Anrok transaction and uses the corrected taxes and due date" do
              described_class.call!(invoice:)

              expect(nango_action_payloads.map { it.dig("input", 0).values_at("id", "issuing_date", "tax_date") }).to eq([
                [invoice.id, "2026-12-08", "2026-12-08"], [invoice.id, "2026-12-09", "2026-12-09"]
              ])
              expect(invoice.reload).to have_attributes(
                status: "finalized", issuing_date: Date.new(2026, 12, 9), payment_due_date: Date.new(2027, 1, 8), # Dec 9 + net 30
                taxes_amount_cents: 350, finalized_at: Time.utc(2026, 12, 9, 5, 0, 1)
              )
              expect(SendWebhookJob).to have_been_enqueued.once.with("invoice.created", invoice)
            end

            context "when midnight falls while applying the taxes" do
              before do
                stub_nango_action({status: 200, body: original_body}, correction)
                allow(Invoices::ComputeAmountsFromFees).to receive(:call).and_wrap_original do |original, **args|
                  travel 2.seconds
                  original.call(**args)
                end
              end

              it "rolls back the stale taxes before publishing the corrected invoice once" do
                described_class.call!(invoice:)

                expect(invoice.reload).to have_attributes(
                  status: "finalized", issuing_date: Date.new(2026, 12, 9), taxes_amount_cents: 350
                )
                expect(fixed_product_fee.reload.applied_taxes.sole.amount_cents).to eq(200)
                expect(SendWebhookJob).to have_been_enqueued.once.with("invoice.created", invoice)
              end
            end

            context "with Avalara" do
              let(:integration_tax) { create(:avalara_integration, organization:) }
              let(:integration_customer_tax) { create(:avalara_customer, integration: integration_tax, customer:) }

              it "keeps one resource pointing to the adjusted transaction" do
                described_class.call!(invoice:)

                expect(nango_action_payloads.map { it.dig("input", 0).values_at("id", "issuing_date") }).to eq([
                  [invoice.id, "2026-12-08"], [invoice.id, "2026-12-09"]
                ])
                expect(invoice.reload.integration_resources.sole.external_id).to eq("transaction-id-12345")
                expect(invoice).to have_attributes(status: "finalized", issuing_date: Date.new(2026, 12, 9), taxes_amount_cents: 350)
              end
            end

            context "when the correction fails" do
              let(:correction) { {status: 501, body: File.read(Rails.root.join("spec/fixtures/integration_aggregator/error_script_response.json"))} }

              it "does not publish the stale result or change the projected dates" do
                described_class.call!(invoice:)

                expect(invoice.reload).to have_attributes(
                  status: "failed", tax_status: "failed", issuing_date: Date.new(2026, 12, 10), payment_due_date: Date.new(2027, 1, 9)
                )
                expect(SendWebhookJob).not_to have_been_enqueued.with("invoice.created", invoice)
              end
            end
          end

          context "with Avalara" do
            let(:integration_tax) { create(:avalara_integration, organization:) }
            let(:integration_customer_tax) { create(:avalara_customer, integration: integration_tax, customer:) }

            it "submits the date saved on the final invoice" do
              described_class.call!(invoice:)

              expect(invoice.reload).to have_attributes(status: "finalized", issuing_date: Date.new(2026, 12, 8))
              expect(nango_action_payloads.sole.dig("input", 0, "issuing_date")).to eq(invoice.issuing_date.iso8601)
            end
          end

          context "when the provider rejects the invoice" do
            let(:body) { File.read(Rails.root.join("spec/fixtures/integration_aggregator/error_script_response.json")) }

            before { stub_nango_action(status: 501, body:) }

            it "keeps the original dates" do
              described_class.call!(invoice:)

              expect(invoice.reload).to have_attributes(
                status: "failed", issuing_date: Date.new(2026, 12, 10), payment_due_date: Date.new(2027, 1, 9)
              )
            end
          end
        end

        context "with a contract renewal that keeps its anchor" do
          let(:customer) { create(:customer, organization:, billing_entity:, subscription_invoice_issuing_date_adjustment: "keep_anchor") }
          let(:invoice) do
            create(:invoice, :pending, customer:, billing_entity:, organization:, invoice_type: :contract,
              tax_status: :pending, issuing_date: Date.new(2026, 2, 1), created_at: Time.utc(2026, 2, 1))
          end
          let(:contract) { create(:contract, organization:, customer:) }

          before do
            create(:billing_operation, organization:, invoice:, reason: :periodic_continuation, billing_at: invoice.created_at,
              contract_rate_card: create(:contract_rate_card, organization:, contract:, rate_card: usage_rate_card))
          end

          it "keeps the issuing date when the provider responds later" do
            travel_to(Time.utc(2026, 2, 4, 23, 59, 59))
            stub_nango_action(lambda { |_request|
              travel 2.seconds
              {status: 200, body:}
            })
            described_class.call!(invoice:)

            expect(a_request(:post, nango_action_endpoint)).to have_been_made.once
            expect(nango_action_payloads.sole.dig("input", 0, "issuing_date")).to eq("2026-02-01")
            expect(invoice.reload).to have_attributes(status: "finalized", issuing_date: Date.new(2026, 2, 1))
          end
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
            perform_enqueued_jobs(only: RecurringAggregationSnapshots::DeleteInvoiceTerminatedContractsJob) do
              expect(pull_taxes_service.call.invoice).to be_finalized
            end
            expect(ContractRecurringAggregationSnapshot.where(contract:)).to be_empty
          end

          context "when the cleanup fails" do
            before do
              allow(RecurringAggregationSnapshots::DeleteInvoiceTerminatedContractsService).to receive(:call!).and_raise(ActiveRecord::LockWaitTimeout)
            end

            it "finalizes the invoice, sends what follows and leaves the cleanup to a job enqueued after the commit" do
              expect { described_class.call(invoice:) }
                .to have_enqueued_job_after_commit(RecurringAggregationSnapshots::DeleteInvoiceTerminatedContractsJob).with(invoice)
              expect(invoice.reload).to be_finalized
              expect(SendWebhookJob).to have_been_enqueued.with("invoice.created", invoice)
              expect(Invoices::GenerateDocumentsJob).to have_been_enqueued.with(hash_including(invoice:))
            end
          end

          context "when the invoice is a draft" do
            before { invoice.update!(status: :draft) }

            it "keeps them for its refreshes" do
              perform_enqueued_jobs(only: RecurringAggregationSnapshots::DeleteInvoiceTerminatedContractsJob) { pull_taxes_service.call }

              expect(ContractRecurringAggregationSnapshot.where(contract:).count).to eq(1)
            end
          end
        end

        context "with catalog wallets enabled on a contract invoice" do
          let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
          let(:customer) { create(:customer, organization:, billing_entity:, currency: "EUR") }
          let(:contract) { create(:contract, organization:, customer:) }
          let(:fixed_product_fee) { create_contract_fee(fixed_rate, 2_000) }
          let(:usage_product_fee) { create_contract_fee(usage_rate, 1_000) }
          let(:wallet) { create(:catalog_wallet, organization:, customer:, contract:, currency: "EUR", balance_cents: 3_000) }
          let(:v1_wallet) do
            create(:wallet, :with_inbound_transaction, organization:, customer:, balance_cents: 10_000, credits_balance: 100.0)
          end

          def create_contract_fee(rate, amount)
            contract_rate_card = create(:contract_rate_card, organization:, contract:, rate_card: rate.rate_card)
            create(:product_fee, invoice:, subscription: nil, contract:, contract_rate_card:, rate_card_rate: rate,
              amount_cents: amount, precise_amount_cents: amount, amount_currency: "EUR",
              properties: {"from_datetime" => started_at.iso8601})
          end

          before do
            invoice.update!(invoice_type: :contract)
            create(:catalog_wallet_transaction, organization:, catalog_wallet: wallet, credit_amount_cents: 3_000) if wallet
            v1_wallet
          end

          shared_examples "a tax request without locking the invoice" do
            it "requests taxes without locking the invoice and skips a stale retry" do
              stale = Invoice.find(invoice.id)
              queries = capture_sql { described_class.call!(invoice:) }

              expect(invoice).to be_finalized
              expect(queries.grep(/FROM "invoices".*FOR UPDATE/)).to be_empty
              described_class.call!(invoice: stale)
              expect(WebMock).to have_requested(:post, endpoint).once
            end
          end

          context "without any wallets" do
            let(:wallet) { nil }
            let(:v1_wallet) { nil }

            it_behaves_like "a tax request without locking the invoice"
          end

          context "with only after-tax credit" do
            it_behaves_like "a tax request without locking the invoice"
          end

          context "with an empty before-tax wallet" do
            before { create(:catalog_wallet, organization:, customer:, contract:, tax_application: :tax_on_purchase) }

            it_behaves_like "a tax request without locking the invoice"
          end

          context "with before-tax credit on another contract" do
            before { create(:catalog_wallet, organization:, customer:, tax_application: :tax_on_purchase, balance_cents: 3_000) }

            it_behaves_like "a tax request without locking the invoice"
          end

          context "when the only before-tax wallet has been terminated" do
            before do
              create(:catalog_wallet, organization:, customer:, contract:, tax_application: :tax_on_purchase,
                balance_cents: 3_000, terminated_at: Time.current)
            end

            it_behaves_like "a tax request without locking the invoice"
          end

          context "when the funded wallet only covers another product" do
            let(:other_wallet) { create(:catalog_wallet, organization:, customer:, contract:, tax_application: :tax_on_purchase, balance_cents: 3_000) }

            before do
              create(:catalog_wallet_transaction, organization:, catalog_wallet: other_wallet, credit_amount_cents: 3_000)
              create(:catalog_wallet_selector, organization:, catalog_wallet: other_wallet,
                selector_type: :product, product: create(:product, organization:), fee_type: nil)
            end

            it "releases the locks before requesting taxes" do
              outer_transactions = ApplicationRecord.connection.open_transactions
              stub_nango_action(lambda { |_request|
                expect(ApplicationRecord.connection.open_transactions).to eq(outer_transactions)
                {status: 200, body:}
              })

              expect(described_class.call!(invoice:).invoice).to be_finalized
              expect(WebMock).to have_requested(:post, endpoint).once
              expect(other_wallet.reload.balance_cents).to eq(3_000)
            end
          end

          context "when all contract fees are zero" do
            let(:fixed_product_fee) { create_contract_fee(fixed_rate, 0) }
            let(:usage_product_fee) { create_contract_fee(usage_rate, 0) }
            let(:body) do
              response = JSON.parse(super())
              response["succeededInvoices"].sole["fees"] = []
              response.to_json
            end

            it "reports a zero line without spending wallet credit" do
              expect(pull_taxes_service.call.invoice).to have_attributes(status: "finalized", total_amount_cents: 0)
              expect(nango_action_payloads.sole.dig("input", 0, "fees")).to contain_exactly(hash_including("amount_cents" => 0))
              expect(wallet.transactions.outbound).to be_empty
            end
          end

          context "with a second wallet taxed on purchase" do
            let(:credit) { 2_000 }
            let(:before_wallet) do
              create(:catalog_wallet, organization:, customer:, contract:, currency: "EUR", balance_cents: credit, tax_application: "tax_on_purchase")
            end
            let(:body) do
              response = JSON.parse(super())
              response["succeededInvoices"].first["fees"].shift
              response.to_json
            end

            before do
              invoice.update!(sub_total_excluding_taxes_amount_cents: 2_000 + 1_000)
              create(:catalog_wallet_transaction, organization:, catalog_wallet: before_wallet, credit_amount_cents: credit)
            end

            it "keeps the invoice locked while submitting the uncovered subtotal and deducts the credit once" do
              outer_transactions = ApplicationRecord.connection.open_transactions
              stub_request(:post, endpoint).to_return do |request|
                expect(ApplicationRecord.connection.open_transactions).to be > outer_transactions
                lines = JSON.parse(request.body).dig("input", 0, "fees")
                expect(invoice.sub_total_excluding_taxes_amount_cents).to eq(lines.sum { it.fetch("amount_cents") })
                {status: 200, body:}
              end

              queries = capture_sql { described_class.call!(invoice:) }
              expect(queries).to include(a_string_matching(/FROM "invoices".*FOR UPDATE/))
              expect(invoice.sub_total_excluding_taxes_amount_cents).to eq(3_000 - credit)
            end

            context "when an earlier debit emptied the before-tax wallet" do
              before do
                Credits::ApplyWalletsService.call!(invoice:, before_tax: true)
                invoice.reload
              end

              it "reuses the debit and sends only the uncovered fee on retry" do
                expect(before_wallet.reload.balance_cents).to be_zero
                expect(described_class.call!(invoice:).invoice).to have_attributes(
                  status: "finalized", prepaid_credit_before_tax_amount_cents: credit,
                  sub_total_excluding_taxes_amount_cents: 3_000 - credit
                )
                expect(nango_action_payloads.sole.dig("input", 0, "fees")).to contain_exactly(
                  hash_including("item_id" => usage_product_fee.id, "amount_cents" => 1_000)
                )
                expect(before_wallet.transactions.outbound.count).to eq(1)
              end
            end

            context "with a provider request limit" do
              let(:limiter) { Throttling::Base.new(:anrok) }
              let(:key) { Digest::SHA2.hexdigest(integration_tax.api_key) }

              before do
                freeze_time
                allow(Throttling).to receive(:storage).and_return(ActiveSupport::Cache::MemoryStore.new)
                allow(Throttling).to receive(:limits).and_return(anrok: {limit: 1, period: 60})
                allow(Throttling).to receive(:for).with(:anrok).and_return(limiter)
                allow(CatalogWallets::Ledger::DebitService).to receive(:call!).and_call_original
              end

              it "retries without writing a debit when the provider is already at its limit" do
                limiter.check(:client, key)

                expect { pull_taxes_service.call }.to raise_error(BaseService::ThrottlingError)
                expect(CatalogWallets::Ledger::DebitService).not_to have_received(:call!)
                expect(nango_action_payloads).to be_empty
                expect(invoice.reload).to have_attributes(status: "pending", tax_status: "pending")
              end

              it "counts a partial payment as one provider request" do
                expect(pull_taxes_service.call.invoice).to be_finalized
                expect(nango_action_payloads.size).to eq(1)
                expect(limiter.check(:client, key)).to be(false)
              end

              context "when the wallet now covers all fees" do
                let(:credit) { 3_000 }

                it "finalizes even when the provider is at its limit" do
                  limiter.check(:client, key)

                  expect(pull_taxes_service.call.invoice).to be_finalized
                  expect(before_wallet.reload.balance_cents).to be_zero
                  expect(nango_action_payloads).to be_empty
                end
              end
            end

            it "reports only the uncovered fee and pays it with the after-tax wallet" do
              stale = Invoice.find(invoice.id)
              expect(pull_taxes_service.call.invoice).to have_attributes(status: "finalized", prepaid_credit_amount_cents: 0,
                prepaid_credit_before_tax_amount_cents: 2_000, prepaid_credit_after_tax_amount_cents: 1_150,
                taxes_amount_cents: 150, total_amount_cents: 0)
              expect(nango_action_payloads.sole.dig("input", 0, "fees")).to contain_exactly(
                hash_including("item_id" => usage_product_fee.id, "amount_cents" => 1_000)
              )
              expect(fixed_product_fee.reload.precise_wallet_coverage_before_tax_amount_cents).to eq(2_000)
              expect(usage_product_fee.reload.precise_wallet_coverage_after_tax_amount_cents).to eq(1_150)
              expect { described_class.call!(invoice: stale) }.not_to change(CatalogWalletTransaction.outbound, :count)
              expect(WebMock).to have_requested(:post, endpoint).once
            end

            context "when only part of the second fee is covered" do
              let(:credit) { 2_500 }
              let(:body) do
                response = JSON.parse(super())
                fee = response["succeededInvoices"].first["fees"].sole
                fee["amount_cents"] = 500
                fee["tax_amount_cents"] = 75
                fee["tax_breakdown"].sole["tax_amount"] = 75
                response.to_json
              end

              it "reports the remaining 500 cents and pays them plus 15% after tax" do
                expect(pull_taxes_service.call.invoice).to have_attributes(prepaid_credit_before_tax_amount_cents: 2_500,
                  taxes_amount_cents: 75, prepaid_credit_after_tax_amount_cents: 575, total_amount_cents: 0)
                expect(nango_action_payloads.sole.dig("input", 0, "fees")).to contain_exactly(
                  hash_including("item_id" => usage_product_fee.id, "amount_cents" => 500)
                )
              end
            end

            context "when new credit covers all fees by the time the job runs" do
              let(:credit) { 3_000 }

              it "skips the provider even with an after-tax wallet" do
                expect(pull_taxes_service.call.invoice).to have_attributes(status: "finalized", taxes_amount_cents: 0,
                  total_amount_cents: 0, prepaid_credit_before_tax_amount_cents: 3_000, prepaid_credit_after_tax_amount_cents: 0)
                expect(nango_action_payloads).to be_empty
                expect(wallet.reload.balance_cents).to eq(3_000)
              end
            end

            context "when the provider rejects the invoice" do
              let(:failure) { Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/failure_response.json").read }

              before { stub_nango_action({status: 200, body: failure}, {status: 200, body:}) }

              it "rolls back coverage and the ledger, then spends once on retry" do
                expect { pull_taxes_service.call }.not_to change(CatalogWalletTransaction.outbound, :count)
                expect(invoice.reload).to have_attributes(status: "failed", tax_status: "failed",
                  prepaid_credit_before_tax_amount_cents: 0, sub_total_excluding_taxes_amount_cents: 2_000 + 1_000)
                expect(fixed_product_fee.reload.precise_wallet_coverage_before_tax_amount_cents).to be_zero
                expect(before_wallet.reload.balance_cents).to eq(credit)

                Invoices::RetryService.call!(invoice:)
                expect(described_class.call!(invoice:).invoice).to have_attributes(status: "finalized", total_amount_cents: 0)
                expect(before_wallet.transactions.outbound.count).to eq(1)
                expect(wallet.transactions.outbound.count).to eq(1)
              end
            end

            context "when the provider times out" do
              before { stub_nango_action_failing_with(Integrations::Aggregator::TimeoutError) }

              it "keeps the original invoice and balance for the job retry" do
                expect { pull_taxes_service.call }.to raise_error(Integrations::Aggregator::TimeoutError)
                expect(invoice.reload).to have_attributes(status: "pending", prepaid_credit_before_tax_amount_cents: 0)
                expect(before_wallet.reload.balance_cents).to eq(credit)
                expect(before_wallet.transactions.outbound).to be_empty
              end
            end
          end

          it "pays the invoice from the contract wallet once the provider's taxes are in, not from v1 wallets" do
            result = pull_taxes_service.call

            expect(result.invoice).to be_finalized
            expect(result.invoice).to have_attributes(
              prepaid_credit_after_tax_amount_cents: 3_000,
              prepaid_credit_amount_cents: 0,
              total_amount_cents: (2_000 + 200) + (1_000 + 150) - 3_000 # fees plus the provider's taxes, minus the wallet
            )
            expect(fixed_product_fee.reload.precise_wallet_coverage_after_tax_amount_cents).to eq(2_000 + 200) # largest first
            expect(usage_product_fee.reload.precise_wallet_coverage_after_tax_amount_cents).to eq(3_000 - 2_200)
            expect(wallet.reload.balance_cents).to eq(0)
            expect(v1_wallet.reload.balance_cents).to eq(10_000)
          end

          context "when the invoice is a draft" do
            before { invoice.update!(status: :draft) }

            it "pays nothing until it finalizes" do
              expect(pull_taxes_service.call.invoice).to have_attributes(prepaid_credit_after_tax_amount_cents: 0, total_amount_cents: 3_350)
              expect(wallet.reload.balance_cents).to eq(3_000)
            end
          end

          context "when a wallet alert write holds the terminated contract", transaction: false do
            let(:contract) { create(:contract, :terminated, organization:, customer:) }

            before do
              create(:billing_operation, organization:, customer:, contract_rate_card: fixed_product_fee.contract_rate_card, invoice:,
                action_type: "close_metered_arrears", processed_at: Time.current)
            end

            it "finalizes the invoice while the write holds the contract" do
              alert_connection = ApplicationRecord.connection_pool.checkout
              service = nil
              service_result = nil

              begin
                # The lock order of UsageMonitoring::CatalogWalletAlerts::BaseService#lock_wallet: the contract, then the wallet
                alert_connection.transaction do
                  alert_connection.execute("SELECT 1 FROM contracts WHERE id = #{alert_connection.quote(contract.id)} FOR SHARE")
                  service = Thread.new do
                    ApplicationRecord.connection_pool.with_connection { described_class.call(invoice: Invoice.find(invoice.id)) }
                  end
                  # The payment commits while the alert holds the contract, and only the refresh flag after it waits.
                  Timeout.timeout(10) { sleep(0.05) until wallet.reload.balance_cents.zero? }
                  expect(invoice.reload).to be_finalized
                  alert_connection.execute("SELECT 1 FROM catalog_wallets WHERE id = #{alert_connection.quote(wallet.id)} FOR NO KEY UPDATE")
                end
                service_result = Timeout.timeout(10) { service.value }
              ensure
                ApplicationRecord.connection_pool.checkin(alert_connection)
                service&.join(10)
              end

              expect(service_result.invoice.reload).to have_attributes(
                status: "finalized", prepaid_credit_after_tax_amount_cents: 3_000
              )
            end
          end

          context "without the catalog_wallets flag" do
            let(:organization) { create(:organization, feature_flags: %w[product_catalog]) }

            it "keeps paying it from v1 wallets" do
              expect(pull_taxes_service.call.invoice).to have_attributes(prepaid_credit_after_tax_amount_cents: 0, prepaid_credit_amount_cents: 3_350)
              expect(wallet.reload.balance_cents).to eq(3_000)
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

      it_behaves_like "publishes a finalized invoice", webhook: "invoice.created", order: :payment_last,
        before_commit: [
          SendWebhookJob,
          Utils::ActivityLog,
          Invoices::GenerateDocumentsJob,
          Integrations::Aggregator::Invoices::CreateJob,
          Integrations::Aggregator::Invoices::Hubspot::CreateJob,
          Invoices::Payments::CreateService
        ] do
        let(:publish_call) { pull_taxes_service.call }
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

      context "when the invoice is a one-off with a payment method and no automatic payment" do
        let(:payment_method) { create(:payment_method, organization:, customer:) }
        let(:add_on) { create(:add_on, organization:, amount_cents: 2_000) }

        let(:invoice) do
          create(
            :invoice,
            :pending,
            :with_tax_error,
            customer:,
            billing_entity:,
            organization:,
            invoice_type: :one_off,
            currency: "EUR",
            tax_status: "pending",
            issuing_date: Time.zone.at(timestamp).to_date,
            payment_method:,
            skip_automatic_payment: true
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
            subscription: nil,
            amount_cents: 2_000
          )
        end

        let(:body) do
          path = Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/success_response_multiple_fees.json")
          response = JSON.parse(File.read(path))
          fee_response = response["succeededInvoices"].first["fees"].first
          response["succeededInvoices"].first["fees"] = [fee_response.merge("item_id" => fee_add_on.id)]

          response.to_json
        end

        before { allow(Invoices::Payments::CreateService).to receive(:call_async) }

        # Current behaviour: unlike the one-off creation and VIES services, this service sends
        # `invoice.created` and ignores both the payment method and `skip_automatic_payment`.
        it "sends invoice.created and requests a payment without the payment method" do
          result = pull_taxes_service.call

          expect(result.invoice).to be_finalized
          expect(result.invoice).to have_attributes(fees_amount_cents: 2_000, taxes_amount_cents: 200, total_amount_cents: 2_200)
          expect(SendWebhookJob).to have_been_enqueued.with("invoice.created", result.invoice)
          expect(SendWebhookJob).not_to have_been_enqueued.with("invoice.one_off_created", Invoice)
          expect(Utils::ActivityLog).to have_produced("invoice.created").with(result.invoice)
          expect(Invoices::Payments::CreateService).to have_received(:call_async).with(invoice: result.invoice).once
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
              .to have_received(:call).with(invoice:, fees: a_collection_containing_exactly(*invoice.fees), allow_fonoa: true)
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
              .to have_received(:call).with(invoice:, fees: a_collection_containing_exactly(*invoice.fees), allow_fonoa: true)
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

        expect(nango_action_payloads.sole.dig("input", 0, "fees").map { |fee| fee["item_id"] }).to eq([fee_subscription.id])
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

        expect(nango_action_payloads.sole.dig("input", 0, "fees").map { |fee| fee["item_id"] }).to eq([fee_subscription.id])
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

      context "when the customer skips zero amount invoices" do
        let(:customer) { create(:customer, organization:, billing_entity:, finalize_zero_amount_invoice: "skip") }

        before { allow(Invoices::Payments::CreateService).to receive(:call_async) }

        it "closes the invoice, enqueues no webhook and no documents job, sends no activity log, and requests no payment" do
          result = pull_taxes_service.call

          expect(result.invoice).to be_closed
          expect(SendWebhookJob).not_to have_been_enqueued
          expect(Utils::ActivityLog).not_to have_produced("invoice.created").with(result.invoice)
          expect(Invoices::GenerateDocumentsJob).not_to have_been_enqueued
          expect(Invoices::Payments::CreateService).not_to have_received(:call_async)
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
          expect(nango_action_payloads.sole.dig("input", 0, "fees")).to contain_exactly(
            hash_including("item_id" => fee_subscription.id, "item_code" => "mapped-product"),
            hash_including("item_id" => fee_charge.id, "item_code" => nil)
          )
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
          stub_nango_action(status: 501, body:)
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

        context "when the provider answers with a server error" do
          before do
            stub_nango_action_failing_with(Integrations::Aggregator::ServerError)
          end

          it "raises ServerError so the job can retry, without failing the invoice" do
            expect { pull_taxes_service.call }.to raise_error(Integrations::Aggregator::ServerError)
            expect(invoice.reload.tax_status).to eq("pending")
          end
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

        expect(Integrations::Aggregator::Taxes::Invoices::CreateDraftService).to have_received(:call)
          .with(invoice:, fees: a_collection_containing_exactly(*invoice.fees), allow_fonoa: true)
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

    context "when the invoice is a credit purchase" do
      let(:customer) { create(:customer, organization:, billing_entity:, payment_provider: "stripe") }
      let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, balance_cents: 5_000) }
      let(:invoice) do
        create(
          :invoice,
          :credit_purchase,
          :open,
          :with_tax_error,
          customer:,
          billing_entity:,
          organization:,
          currency: "EUR",
          tax_status: :pending,
          fees_amount_cents: 8_000,
          sub_total_excluding_taxes_amount_cents: 8_000,
          sub_total_including_taxes_amount_cents: 8_000,
          total_amount_cents: 8_000,
          issuing_date: Time.zone.at(timestamp).to_date
        )
      end
      let(:wallet_transaction) do
        create(
          :catalog_wallet_transaction,
          :pending,
          organization:,
          catalog_wallet:,
          invoice:,
          purchase_amount_cents: 8_000,
          credit_amount_cents: 10_000
        )
      end
      let(:purchase_fee) do
        create(:credit_purchase_fee, invoice:, organization:, billing_entity:, wallet_transaction:, amount_cents: 8_000)
      end
      let(:fee_subscription) { nil }
      let(:fee_charge) { nil }
      let(:prepaid_credit_mapping) do
        create(
          :anrok_collection_mapping,
          integration: integration_tax,
          organization:,
          mapping_type: :prepaid_credit,
          settings: {external_id: "prepaid-credit"}
        )
      end
      # 10% of the 80.00 purchase: 8.00 of tax
      let(:body) do
        {
          succeededInvoices: [{
            id: invoice.id,
            issuing_date: Time.current.to_date.iso8601,
            sub_total_excluding_taxes: 8_000,
            taxes_amount_cents: 800,
            currency: "EUR",
            fees: [{
              item_id: purchase_fee.id,
              item_code: "prepaid-credit",
              amount_cents: 8_000,
              tax_amount_cents: 800,
              tax_breakdown: [{name: "GST/HST", rate: "0.10", tax_amount: 800, type: "tax"}]
            }]
          }],
          failedInvoices: []
        }.to_json
      end

      before do
        prepaid_credit_mapping
        purchase_fee
        create(:wallet, customer:, organization:, balance_cents: 1_000, credits_balance: 10)
        create(:credit_note, customer:, organization:, invoice: create(:invoice, customer:, organization:))
      end

      it "estimates the taxes with the provider draft endpoint" do
        pull_taxes_service.call

        payload = nango_action_payloads.sole
        expect(payload["action_name"]).to eq("anrok-create-ephemeral-transaction")
        expect(payload.dig("input", 0, "fees").sole).to include("item_id" => purchase_fee.id, "item_code" => "prepaid-credit")
      end

      it "applies the provider taxes and keeps the invoice open" do
        freeze_time do
          number = invoice.number

          result = pull_taxes_service.call

          expect(result).to be_success
          expect(invoice.reload).to have_attributes(
            status: "open",
            tax_status: "succeeded",
            number:,
            taxes_amount_cents: 800,
            total_amount_cents: 8_800,
            issuing_date: Time.current.to_date,
            payment_due_date: Time.current.to_date
          )
          expect(purchase_fee.reload).to have_attributes(taxes_amount_cents: 800)
          expect(wallet_transaction.reload).to be_pending
        end
      end

      it "applies no credit note credit and no prepaid credit" do
        expect(pull_taxes_service.call).to be_success

        expect(invoice.reload).to have_attributes(
          tax_status: "succeeded",
          total_amount_cents: 8_800,
          credit_notes_amount_cents: 0,
          prepaid_credit_amount_cents: 0
        )
        expect(invoice.credits).to be_empty
        expect(WalletTransaction.where(invoice:)).to be_empty
      end

      it "requests the payment with no wait" do
        expect { pull_taxes_service.call }
          .to have_enqueued_job(Invoices::Payments::CreateJob)
          .with(invoice:, payment_provider: :stripe, payment_method_params: {})
          .at(:no_wait)
          .exactly(:once)
      end

      it "sends no invoice.created webhook" do
        expect { pull_taxes_service.call }.not_to have_enqueued_job(SendWebhookJob).with("invoice.created", anything)
      end

      it "leaves the finalization to the payment" do
        expect { pull_taxes_service.call }.not_to have_enqueued_job(Invoices::FinalizeCreditPurchaseJob)
      end

      context "when the invoice is finalized before its payment" do
        let(:wallet_transaction) do
          create(
            :catalog_wallet_transaction,
            :pending,
            organization:,
            catalog_wallet:,
            invoice:,
            invoice_requires_successful_payment: false,
            purchase_amount_cents: 8_000,
            credit_amount_cents: 10_000
          )
        end

        it "applies the provider taxes and keeps the invoice open with a pending entry" do
          expect(pull_taxes_service.call).to be_success

          expect(invoice.reload).to have_attributes(
            status: "open",
            tax_status: "succeeded",
            taxes_amount_cents: 800,
            total_amount_cents: 8_800
          )
          expect(wallet_transaction.reload).to be_pending
        end

        context "when the customer's day changes" do
          let(:customer) { create(:customer, organization:, billing_entity:, timezone: "America/Los_Angeles") }
          let(:retried_on) { Date.new(2026, 12, 4) }

          # 23:59:59 on December 4 in Los Angeles.
          around { |example| travel_to(Time.utc(2026, 12, 5, 7, 59, 59)) { example.run } }

          before { invoice.update!(issuing_date: retried_on, payment_due_date: retried_on + 30.days, net_payment_term: 30) }

          it "keeps the day sent to the provider when midnight falls before its answer" do
            stub_nango_action(lambda { |_request|
              travel 2.seconds
              {status: 200, body:}
            })
            perform_enqueued_jobs(only: Invoices::FinalizeCreditPurchaseJob) { described_class.call!(invoice:) }

            expect(nango_action_payloads.sole.dig("input", 0)).to include("issuing_date" => "2026-12-04", "tax_date" => "2026-12-04")
            expect(invoice.reload).to have_attributes(
              status: "finalized", issuing_date: Date.new(2026, 12, 4), payment_due_date: Date.new(2027, 1, 3) # Dec 4 + net 30
            )
          end

          it "taxes and dates the purchase on the job's day when midnight falls before the job" do
            travel 2.seconds
            perform_enqueued_jobs(only: Invoices::FinalizeCreditPurchaseJob) { described_class.call!(invoice:) }

            expect(nango_action_payloads.sole.dig("input", 0)).to include("issuing_date" => "2026-12-05", "tax_date" => "2026-12-05")
            expect(invoice.reload).to have_attributes(
              status: "finalized", issuing_date: Date.new(2026, 12, 5), payment_due_date: Date.new(2027, 1, 4) # Dec 5 + net 30
            )
          end
        end

        it "finalizes the purchase in a job once the taxes commit" do
          expect { pull_taxes_service.call }
            .to have_enqueued_job_after_commit(Invoices::FinalizeCreditPurchaseJob).with(invoice).exactly(:once)
        end

        it "leaves the entry pending once the job finalizes the invoice" do
          perform_enqueued_jobs(only: Invoices::FinalizeCreditPurchaseJob) { pull_taxes_service.call }

          expect(invoice.reload).to have_attributes(status: "finalized", payment_status: "pending", total_amount_cents: 8_800)
          expect(wallet_transaction.reload).to be_pending
          expect(catalog_wallet.reload.balance_cents).to eq(5_000)
        end

        it "requests no payment and sends no invoice.created" do
          expect { pull_taxes_service.call }
            .to not_have_enqueued_job(Invoices::Payments::CreateJob)
            .and not_have_enqueued_job(SendWebhookJob).with("invoice.created", anything)
            .and not_have_enqueued_job(Integrations::Aggregator::Invoices::CreateJob)
        end

        context "when the provider refuses the purchase" do
          let(:body) do
            File.read(Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/failure_response.json"))
          end

          it "keeps the invoice visible as failed and fails the entry" do
            expect { pull_taxes_service.call }
              .to not_have_enqueued_job(Invoices::FinalizeCreditPurchaseJob)
              .and not_have_enqueued_job(Invoices::Payments::CreateJob)

            expect(invoice.reload).to have_attributes(status: "failed", tax_status: "failed")
            expect(wallet_transaction.reload).to be_failed
          end
        end
      end

      context "when the customer is linked to Fonoa and Fonoa refuses the purchase" do
        let(:fonoa_integration) { create(:fonoa_integration, organization:) }
        let(:integration_customer_tax) { create(:fonoa_customer, integration: fonoa_integration, customer:) }

        before do
          create(:fonoa_collection_mapping, integration: fonoa_integration, mapping_type: :fallback_item, settings: {external_id: "fs_0504020000", external_name: "SaaS"})
          stub_request(:post, "https://api-demo.fonoa.com/tax/v2/calculations").to_return(status: 400, body: {message: "bad"}.to_json)
        end

        it "closes the invoice through the credit purchase path and sends the provider error once" do
          expect { pull_taxes_service.call }
            .to have_enqueued_job(SendWebhookJob).with("customer.tax_provider_error", customer, hash_including(provider_error: hash_including(error_code: "validation"))).once

          expect(invoice.reload).to have_attributes(status: "closed", tax_status: "failed")
          expect(wallet_transaction.reload).to be_failed
        end
      end

      context "when the customer is linked to Fonoa and Fonoa taxes the purchase" do
        let(:fonoa_integration) { create(:fonoa_integration, organization:) }
        let(:integration_customer_tax) { create(:fonoa_customer, integration: fonoa_integration, customer:) }
        let(:request_bodies) { [] }

        before do
          create(:fonoa_collection_mapping, integration: fonoa_integration, mapping_type: :fallback_item, settings: {external_id: "fs_0504020000", external_name: "SaaS"})
          calculation = {
            data: {
              id: "calc_1",
              result: {
                total_net: "80.00",
                total_taxes: [{type: "indirect", tax_type: "VAT", amount: "16.00"}],
                items: [{id: purchase_fee.id, indirect_tax_amount: "16.00", tax_breakdown: [{name: "VAT", rate: "0.2", amount: "16.00", type: "vat"}]}]
              }
            }
          }
          stub_request(:post, "https://api-demo.fonoa.com/tax/v2/calculations").to_return do |request|
            request_bodies << JSON.parse(request.body)
            {status: 200, body: calculation.to_json, headers: {"Content-Type" => "application/json"}}
          end
        end

        it "applies the taxes without a transaction id, a stored calculation or a commit" do
          expect { pull_taxes_service.call }.not_to have_enqueued_job(Integrations::Fonoa::Taxes::CommitJob)

          expect(invoice.reload).to have_attributes(tax_status: "succeeded", taxes_amount_cents: 1_600)
          expect(request_bodies.sole.dig("transaction", "id")).to be_nil
          expect(IntegrationResource.where(syncable: invoice)).to be_empty
        end
      end

      context "when the organization has used a checkout URL" do
        before { create(:payment_intent, invoice: create(:invoice, customer:, organization:)) }

        it "requests the payment with no wait" do
          expect { pull_taxes_service.call }
            .to have_enqueued_job(Invoices::Payments::CreateJob)
            .with(invoice:, payment_provider: :stripe, payment_method_params: {})
            .at(:no_wait)
            .exactly(:once)
        end
      end

      context "with the draft taxes cache" do
        let(:second_invoice) do
          create(
            :invoice,
            :credit_purchase,
            :open,
            customer:,
            billing_entity:,
            organization:,
            currency: "EUR",
            tax_status: :pending,
            fees_amount_cents: 8_000,
            sub_total_excluding_taxes_amount_cents: 8_000,
            sub_total_including_taxes_amount_cents: 8_000,
            total_amount_cents: 8_000,
            issuing_date: Time.zone.at(timestamp).to_date
          )
        end
        let(:second_wallet_transaction) do
          create(
            :catalog_wallet_transaction,
            :pending,
            organization:,
            catalog_wallet:,
            invoice: second_invoice,
            purchase_amount_cents: 8_000,
            credit_amount_cents: 10_000
          )
        end
        let(:second_fee) do
          create(
            :credit_purchase_fee,
            invoice: second_invoice,
            organization:,
            billing_entity:,
            wallet_transaction: second_wallet_transaction,
            amount_cents: 8_000
          )
        end

        before do
          allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
          second_fee
        end

        it "reuses the cached taxes for an identical second purchase" do
          pull_taxes_service.call
          described_class.call(invoice: second_invoice)

          expect(a_request(:post, nango_action_endpoint)).to have_been_made.once
          expect(second_fee.reload).to have_attributes(taxes_amount_cents: 800)
          expect(second_fee.applied_taxes.count).to eq(1)
          expect(second_invoice.reload).to have_attributes(taxes_amount_cents: 800, total_amount_cents: 8_800)
        end
      end

      shared_examples "a refused purchase" do |error_details|
        it "closes the invoice and fails the entry" do
          freeze_time do
            expect { pull_taxes_service.call }.not_to change { catalog_wallet.reload.balance_cents }.from(5_000)

            expect(invoice.reload).to have_attributes(status: "closed", tax_status: "failed", taxes_amount_cents: 0)
            expect(invoice.error_details.tax_error.map(&:details)).to eq([error_details])
            expect(wallet_transaction.reload).to have_attributes(status: "failed", failed_at: Time.current)
          end
        end

        it "returns a success" do
          expect(pull_taxes_service.call).to be_success
        end

        it "sends one tax provider error webhook once the close commits" do
          expect { pull_taxes_service.call }
            .to have_enqueued_job_after_commit(SendWebhookJob)
            .with(
              "customer.tax_provider_error",
              customer,
              provider: "anrok",
              provider_code: integration_tax.code,
              provider_error: {message: error_details["tax_error_message"], error_code: error_details["tax_error"]}
            )
            .exactly(:once)
        end

        it "requests no payment" do
          expect { pull_taxes_service.call }.not_to have_enqueued_job(Invoices::Payments::CreateJob)
        end

        context "when the first close cannot take the wallet lock" do
          before do
            attempts = 0
            allow(Invoices::CloseCreditPurchaseService).to receive(:call!).and_wrap_original do |original, **args|
              attempts += 1
              raise BaseLockService::FailedToAcquireLock if attempts == 1

              original.call(**args)
            end
          end

          it "sends one webhook across both attempts" do
            expect do
              expect { pull_taxes_service.call }.to raise_error(BaseLockService::FailedToAcquireLock)
              described_class.call(invoice: Invoice.find(invoice.id))
            end.to have_enqueued_job(SendWebhookJob).with("customer.tax_provider_error", customer, anything).exactly(:once)

            expect(invoice.reload).to have_attributes(status: "closed", tax_status: "failed")
          end
        end

        context "when the service runs again" do
          before { described_class.call(invoice: Invoice.find(invoice.id)) }

          it "changes nothing" do
            expect { pull_taxes_service.call }
              .to not_change { invoice.reload.attributes }
              .and not_change { wallet_transaction.reload.attributes }
              .and not_change { invoice.error_details.tax_error.map(&:id) }
              .and not_have_enqueued_job(SendWebhookJob)
              .and not_have_enqueued_job(Invoices::Payments::CreateJob)
          end
        end
      end

      context "when the provider refuses the purchase" do
        let(:body) do
          File.read(Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/failure_response.json"))
        end

        it_behaves_like "a refused purchase", {"tax_error" => "taxDateTooFarInFuture", "tax_error_message" => "Service failure"}

        it "records no tax error on the customer" do
          pull_taxes_service.call

          expect(customer.error_details.tax_error).to be_empty
        end
      end

      context "when the provider cannot resolve the customer's address" do
        let(:body) do
          response = JSON.parse(File.read(Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/failure_response.json")))
          response["failedInvoices"].first["validation_errors"] = {"type" => "customerAddressCouldNotResolve"}
          response.to_json
        end

        it_behaves_like "a refused purchase", {"tax_error" => "customerAddressCouldNotResolve", "tax_error_message" => "Service failure"}

        it "records a tax error on the customer" do
          pull_taxes_service.call

          expect(customer.error_details.tax_error.sole.details).to eq(
            {"tax_error" => "customerAddressCouldNotResolve", "tax_error_message" => "Service failure"}
          )
        end
      end

      context "when the provider answers with an HTTP error" do
        let(:error_body) { {type: "InvalidAddress", payload: {message: "The address could not be resolved"}}.to_json }

        before { stub_nango_action(status: 422, body: error_body) }

        it_behaves_like "a refused purchase", {"tax_error" => "InvalidAddress", "tax_error_message" => "The address could not be resolved"}
      end

      context "when the provider is rate limited" do
        let(:body) do
          File.read(Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/api_limit_response.json"))
        end

        it "raises for a retry and leaves the purchase waiting" do
          expect { pull_taxes_service.call }
            .to raise_error(Integrations::Aggregator::ServerContentionError)
            .and not_have_enqueued_job(SendWebhookJob)

          expect(invoice.reload).to have_attributes(status: "open", tax_status: "pending")
          expect(wallet_transaction.reload).to be_pending
        end
      end

      context "when the purchase is closed" do
        let(:invoice) do
          create(:invoice, :credit_purchase, customer:, billing_entity:, organization:, status: :closed, tax_status: :pending)
        end

        it "does not call the provider" do
          expect { pull_taxes_service.call }.not_to change { invoice.reload.attributes }

          expect(a_request(:post, nango_action_endpoint)).not_to have_been_made
        end
      end
    end

    context "when the customer is linked to Fonoa" do
      let(:billing_entity) { create(:billing_entity, organization:, code: "entity_fr", country: "FR") }
      let(:customer) { create(:customer, organization:, billing_entity:, country: "FR", timezone: "Europe/Paris") }
      let(:fonoa_integration) { create(:fonoa_integration, organization:) }
      let(:integration_customer_tax) { create(:fonoa_customer, integration: fonoa_integration, customer:) }
      let(:integration_collection_mapping) do
        create(:fonoa_collection_mapping, integration: fonoa_integration, mapping_type: :fallback_item, settings: {external_id: "fs_0504020000", external_name: "SaaS"})
      end
      let(:calculations_url) { "https://api-demo.fonoa.com/tax/v2/calculations" }
      let(:subtotal_cents) { 3_000 }
      let(:line_ids) { [fee_subscription, fee_charge].sort_by { |fee| [fee.created_at, fee.id] }.map(&:id) }
      let(:tax_by_line) { {fee_subscription.id => "4.00", fee_charge.id => "2.00"} }
      let(:total_taxes) { [{type: "indirect", tax_type: "VAT", amount: "6.00"}] } # 4.00 + 2.00
      let(:calculation_response) do
        items = line_ids.map do |id|
          {id:, indirect_tax_amount: tax_by_line.fetch(id), tax_breakdown: [{name: "VAT", rate: "0.2", amount: tax_by_line.fetch(id), type: "vat"}]}
        end
        {data: {id: "calc_1", result: {total_net: "30.00", total_taxes:, items:}}}.to_json
      end
      let(:request_bodies) { [] }

      before do
        invoice.update!(sub_total_excluding_taxes_amount_cents: subtotal_cents)
        stub_request(:post, calculations_url).to_return do |request|
          request_bodies << JSON.parse(request.body)
          {status: 200, body: calculation_response, headers: {"Content-Type" => "application/json"}}
        end
      end

      context "when the invoice is pending" do
        it "finalizes the invoice with the Fonoa taxes and stores the calculation" do
          expect { pull_taxes_service.call }
            .to have_enqueued_job_after_commit(Integrations::Fonoa::Taxes::CommitJob).with(invoice)

          expect(invoice.reload).to have_attributes(status: "finalized", tax_status: "succeeded", taxes_amount_cents: 600)
          expect(fee_subscription.reload.taxes_amount_cents).to eq(400)
          expect(fee_charge.reload.taxes_amount_cents).to eq(200)
          expect(invoice.error_details.tax_error).to be_empty
          expect(IntegrationResource.where(syncable: invoice).sole).to have_attributes(
            integration: fonoa_integration,
            external_id: "calc_1",
            resource_type: "invoice"
          )
          expect(request_bodies.sole.dig("transaction", "id")).to eq(invoice.id)
          expect(SendWebhookJob).to have_been_enqueued.with("invoice.created", invoice)
        end

        it "sends the issuing date set by the finalization and no invoice number" do
          travel_to(Time.zone.parse("2026-12-16T23:30:00Z")) do
            invoice.update!(issuing_date: Date.new(2026, 12, 1))

            pull_taxes_service.call
          end

          expect(invoice.reload.issuing_date).to eq(Date.new(2026, 12, 17)) # 00:30 in Paris
          expect(request_bodies.sole.dig("transaction", "date")).to eq("2026-12-17T00:00:00+01:00")
          expect(request_bodies.sole.dig("transaction", "description")).to eq("lago_invoice:#{invoice.id}")
        end

        context "when Fonoa is unavailable" do
          before { stub_request(:post, calculations_url).to_return(status: 503, body: "") }

          it "raises for the job to retry and leaves the invoice pending" do
            expect { pull_taxes_service.call }.to raise_error(Integrations::Fonoa::TransientError)

            expect(invoice.reload).to have_attributes(status: "pending", tax_status: "pending")
            expect(invoice.error_details.tax_error).to be_empty
          end
        end

        context "when Fonoa answers without a calculation id" do
          let(:calculation_response) do
            items = line_ids.map do |id|
              {id:, indirect_tax_amount: tax_by_line.fetch(id), tax_breakdown: [{name: "VAT", rate: "0.2", amount: tax_by_line.fetch(id), type: "vat"}]}
            end
            {data: {result: {total_net: "30.00", total_taxes:, items:}}}.to_json
          end

          it "fails the invoice and stores no calculation" do
            expect { pull_taxes_service.call }.not_to have_enqueued_job(Integrations::Fonoa::Taxes::CommitJob)

            expect(invoice.reload).to have_attributes(status: "failed", tax_status: "failed")
            expect(invoice.error_details.tax_error.sole.details).to include("tax_error" => "calculation_id_missing")
            expect(IntegrationResource.where(syncable: invoice)).to be_empty
          end
        end
      end

      %i[draft open].each do |status|
        context "when the invoice is #{status}" do
          before do
            invoice.update!(status:)
            # An open invoice is processed only while its subscription waits for a payment.
            if status == :open
              allow(invoice).to receive(:subscription_gated?).and_return(true)
              allow(Invoices::Payments::CreateService).to receive(:call_async)
            end
          end

          it "applies the taxes without a transaction id, a stored calculation or a commit" do
            expect { pull_taxes_service.call }.not_to have_enqueued_job(Integrations::Fonoa::Taxes::CommitJob)

            expect(invoice.reload).to have_attributes(status: status.to_s, tax_status: "succeeded", taxes_amount_cents: 600)
            expect(IntegrationResource.where(syncable: invoice)).to be_empty
            expect(request_bodies.sole.dig("transaction", "id")).to be_nil
          end
        end
      end

      context "when the invoice is a regenerated advance_charges invoice" do
        before { allow(invoice).to receive(:regenerated_advance_charges?).and_return(true) }

        it "applies the taxes without a transaction id or a commit" do
          expect { described_class.call(invoice:) }.not_to have_enqueued_job(Integrations::Fonoa::Taxes::CommitJob)

          expect(request_bodies.sole.dig("transaction", "id")).to be_nil
          expect(IntegrationResource.where(syncable: invoice)).to be_empty
        end
      end

      context "with a contract invoice of Product fees" do
        let(:invoice) do
          create(:invoice, :pending, customer:, billing_entity:, organization:, invoice_type: :contract, currency: "EUR",
            tax_status: :pending, issuing_date: Date.new(2026, 12, 10), expected_finalization_date: Date.new(2026, 12, 10),
            payment_term: {term_type: "net", days: 30}, net_payment_term: 30, payment_due_date: Date.new(2027, 1, 9))
        end
        let(:product) { create(:product, organization:) }
        let(:rate_card_rate) { create(:rate_card_rate, organization:, rate_card: create(:rate_card, organization:, product:)) }
        let(:fee_subscription) do
          create(:product_fee, invoice:, subscription:, rate_card_rate:, amount_cents: 2_000, precise_amount_cents: 2_000)
        end
        let(:fee_charge) do
          create(:product_fee, invoice:, subscription:, rate_card_rate:, amount_cents: 1_000, precise_amount_cents: 1_000)
        end

        around { |example| travel_to(Time.utc(2026, 12, 8, 12)) { example.run } }

        before do
          create(:fonoa_mapping, integration: fonoa_integration, mappable: product,
            settings: {external_id: "fs_0102010000", external_name: "Product"})
        end

        it "taxes the lines with the Product tax code and commits the calculation" do
          expect { described_class.call!(invoice:) }
            .to have_enqueued_job_after_commit(Integrations::Fonoa::Taxes::CommitJob).with(invoice)

          expect(invoice.reload).to have_attributes(
            status: "finalized", taxes_amount_cents: 600,
            issuing_date: Date.new(2026, 12, 8), payment_due_date: Date.new(2027, 1, 7) # Dec 8 + net 30
          )
          expect(request_bodies.sole.dig("transaction", "date")).to eq("2026-12-08T00:00:00+01:00")
          expect(request_bodies.sole.dig("transaction", "items").pluck("tax_category_code")).to eq(%w[fs_0102010000 fs_0102010000])
          expect(IntegrationResource.where(syncable: invoice).sole).to have_attributes(external_id: "calc_1", resource_type: "invoice")
        end

        context "when the tax request crosses customer-local midnight" do
          before do
            travel_to(Time.utc(2026, 12, 8, 22, 59, 59)) # 23:59:59 in Paris
            calculation_ids = %w[calc_1 calc_2].each
            stub_request(:post, calculations_url).to_return do |request|
              request_bodies << JSON.parse(request.body)
              travel 2.seconds if request_bodies.one?
              body = JSON.parse(calculation_response)
              body["data"]["id"] = calculation_ids.next
              {status: 200, body: body.to_json, headers: {"Content-Type" => "application/json"}}
            end
          end

          it "calls Fonoa again with the new date and commits the second calculation" do
            expect { described_class.call!(invoice:) }
              .to have_enqueued_job_after_commit(Integrations::Fonoa::Taxes::CommitJob).with(invoice)

            expect(request_bodies.map { it.dig("transaction", "date") }).to eq(%w[2026-12-08T00:00:00+01:00 2026-12-09T00:00:00+01:00])
            expect(invoice.reload).to have_attributes(status: "finalized", issuing_date: Date.new(2026, 12, 9))
            expect(IntegrationResource.where(syncable: invoice).sole).to have_attributes(external_id: "calc_2", resource_type: "invoice")
          end
        end
      end

      context "when the Fonoa tax total does not match its line taxes" do
        let(:total_taxes) { [{type: "indirect", tax_type: "VAT", amount: "7.00"}] } # lines add up to 6.00

        it "fails the invoice with the original amounts and stores nothing" do
          original = invoice.reload.slice(:taxes_amount_cents, :total_amount_cents, :sub_total_including_taxes_amount_cents)

          expect { pull_taxes_service.call }.not_to have_enqueued_job(Integrations::Fonoa::Taxes::CommitJob)

          expect(invoice.reload).to have_attributes(status: "failed", tax_status: "failed", **original.symbolize_keys)
          expect(invoice.error_details.tax_error.sole.details).to include("tax_error" => "amount_mismatch")
          expect(IntegrationResource.where(syncable: invoice)).to be_empty
          expect(SendWebhookJob).to have_been_enqueued.with("customer.tax_provider_error", customer, anything).once
        end
      end

      context "when the lines do not add up to the invoice subtotal" do
        let(:subtotal_cents) { 2_999 }

        it "fails the invoice without calling Fonoa" do
          expect { pull_taxes_service.call }.not_to have_enqueued_job(Integrations::Fonoa::Taxes::CommitJob)

          expect(invoice.reload).to have_attributes(status: "failed", tax_status: "failed")
          expect(invoice.error_details.tax_error.sole.details).to include("tax_error" => "amount_mismatch")
          expect(request_bodies).to be_empty
          expect(IntegrationResource.where(syncable: invoice)).to be_empty
        end
      end

      context "when Fonoa answers 400" do
        before do
          stub_request(:post, calculations_url).to_return(status: 400, body: {message: "bad"}.to_json)
        end

        it "fails the invoice and sends the provider error webhook once" do
          result = pull_taxes_service.call

          expect(result).to be_success
          expect(invoice.reload).to have_attributes(status: "failed", tax_status: "failed")
          expect(invoice.error_details.tax_error.sole.details).to include("tax_error" => "validation")
          expect(IntegrationResource.where(syncable: invoice)).to be_empty
          expect(SendWebhookJob).to have_been_enqueued
            .with("customer.tax_provider_error", customer, hash_including(provider: "fonoa", provider_error: hash_including(error_code: "validation")))
            .once
        end
      end
    end
  end
end
