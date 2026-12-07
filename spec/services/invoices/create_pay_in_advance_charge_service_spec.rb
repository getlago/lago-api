# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::CreatePayInAdvanceChargeService do
  subject(:invoice_service) do
    described_class.new(metered_item:, billing_context:, timestamp: timestamp.to_i)
  end

  let(:timestamp) { Time.zone.now.beginning_of_month }
  let(:organization) { create(:organization) }
  let(:billing_entity) { customer.billing_entity }
  let(:billable_metric) { create(:billable_metric, organization:) }
  let(:customer) { create(:customer, organization:) }
  let(:plan) { create(:plan, organization:) }
  let(:subscription) { create(:subscription, customer:, plan:) }
  let(:billing_context) { Billing::Context.from(subscription:) }
  let(:charge) { create(:standard_charge, :pay_in_advance, billable_metric:, plan:) }
  let(:charge_filter) { nil }

  let(:email_settings) { ["invoice.finalized", "credit_note.created"] }

  let(:event) do
    Events::CommonFactory.new_instance(
      source: create(
        :event,
        external_subscription_id: subscription.external_id,
        external_customer_id: customer.external_id,
        organization_id: organization.id
      )
    )
  end

  let(:metered_item) do
    Fees::ChargeService::MeteredItem.from_charge(
      charge:,
      boundaries: BillingPeriodBoundaries.new(
        from_datetime: event.timestamp,
        to_datetime: event.timestamp,
        charges_from_datetime: event.timestamp,
        charges_to_datetime: event.timestamp,
        charges_duration: 0,
        timestamp: event.timestamp
      ),
      event: Events::CommonFactory.new_instance(source: event)
    )
  end

  before do
    create(:tax, :applied_to_billing_entity, organization:)
    billing_entity.update!(email_settings:)
  end

  describe "#call" do
    let(:aggregation_result) do
      BillableMetrics::Aggregations::BaseService::Result.new.tap do |result|
        result.aggregation = 9
        result.count = 4
        result.options = {}
      end
    end

    let(:charge_result) do
      Charges::ApplyPayInAdvanceChargeModelService::Result.new.tap do |result|
        result.amount = 10
        result.precise_amount = 10.0
        result.unit_amount = 0.01111111111
        result.count = 1
        result.units = 9
        result.amount_details = {}
      end
    end

    before do
      allow(Charges::PayInAdvanceAggregationService).to receive(:call)
        .with(
          metered_item: have_attributes(charge:, event:),
          billing_context: instance_of(Billing::Context)
        )
        .and_return(aggregation_result)

      allow(Charges::ApplyPayInAdvanceChargeModelService).to receive(:call)
        .with(metered_item: have_attributes(charge:, event:), aggregation_result:, properties: Hash)
        .and_return(charge_result)

      allow(Invoices::TransitionToFinalStatusService).to receive(:call).and_call_original
    end

    context "when calculating fees without an existing transaction", transaction: false do
      let(:aggregation_isolations) { [] }

      before do
        allow(Charges::PayInAdvanceAggregationService).to receive(:call).and_wrap_original do |method, **kwargs|
          aggregation_isolations << ApplicationRecord.connection.select_value("SHOW transaction_isolation")
          method.call(**kwargs)
        end
        allow(Charges::ApplyPayInAdvanceChargeModelService).to receive(:call).and_return(charge_result)
      end

      it "calculates the invoiceable fee in a repeatable-read transaction" do
        expect(invoice_service.call).to be_success
        expect(aggregation_isolations).to eq(["repeatable read"])
      end
    end

    it "creates an invoice" do
      result = invoice_service.call

      expect(result).to be_success

      expect(result.invoice.issuing_date.to_date).to eq(timestamp)
      expect(result.invoice.payment_due_date.to_date).to eq(timestamp)
      expect(result.invoice.organization_id).to eq(organization.id)
      expect(result.invoice.customer_id).to eq(customer.id)
      expect(result.invoice.invoice_type).to eq("subscription")
      expect(result.invoice.payment_status).to eq("pending")

      expect(result.invoice.fees.where(fee_type: :charge).count).to eq(1)
      expect(result.invoice.fees.first).to have_attributes(
        subscription:,
        charge:,
        amount_cents: 10,
        precise_amount_cents: 10.0,
        amount_currency: "EUR",
        taxes_rate: 20.0,
        taxes_amount_cents: 2,
        taxes_precise_amount_cents: 2.0,
        fee_type: "charge",
        pay_in_advance: true,
        invoiceable: charge,
        units: 9,
        properties: Hash,
        events_count: 1,
        charge_filter: nil,
        pay_in_advance_event_id: event.id,
        payment_status: "pending",
        unit_amount_cents: 1,
        precise_unit_amount: 0.01111111111
      )

      expect(result.invoice.currency).to eq(subscription.plan_amount_currency)
      expect(result.invoice.fees_amount_cents).to eq(10)

      expect(result.invoice.taxes_amount_cents).to eq(2)
      expect(result.invoice.taxes_rate).to eq(20)
      expect(result.invoice.applied_taxes.count).to eq(1)

      expect(result.invoice.total_amount_cents).to eq(12)

      expect(Invoices::TransitionToFinalStatusService).to have_received(:call).with(invoice: result.invoice)
      expect(result.invoice).to be_finalized
    end

    it "returns a validation failure when the charge fee already exists" do
      invoice_service.call

      retry_result = invoice_service.call

      expect(retry_result.error.messages).to eq(pay_in_advance_event_transaction_id: ["pay_in_advance_fee_already_exists"])
      expect(Fee.where(pay_in_advance_event_transaction_id: event.transaction_id).count).to eq(1)
    end

    it "enqueues the fee webhook once with the fee attached to its invoice" do
      invoice = invoice_service.call.invoice

      expect(SendWebhookJob).to have_been_enqueued.with("fee.created", invoice.fees.sole).once
    end

    it "creates InvoiceSubscription object" do
      expect { invoice_service.call.invoice }.to change(InvoiceSubscription, :count).by(1)
    end

    context "when the metered item is backed by a billing segment" do
      let(:contract) { create(:contract, organization:, customer:, billing_entity:, purchase_order_number: "PO-CONTRACT-123") }
      let(:product) { create(:product, :metered, organization:, billable_metric:) }
      let(:rate_card) { create(:rate_card, :advance, organization:, product:, display_on_invoice: false) }
      let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:, rate_card:) }
      let(:billing_segment) do
        create(
          :billing_segment,
          organization:,
          customer:,
          contract:,
          contract_rate_card:,
          currency: "EUR",
          rate_properties: {"amount" => "10"}
        )
      end
      let(:event) do
        source = create(
          :event,
          external_subscription_id: contract.external_id,
          external_customer_id: customer.external_id,
          organization_id: organization.id,
          code: billable_metric.code
        )
        Events::CommonFactory.new_instance(source:)
      end
      let(:metered_item) { Fees::ChargeService::MeteredItem.from_billing_segment(billing_segment:, event:) }
      let(:billing_context) { Billing::Context.from(contract:) }

      before do
        allow(Charges::PayInAdvanceAggregationService).to receive(:call)
          .with(metered_item:, billing_context: an_object_having_attributes(contract:))
          .and_return(aggregation_result)
        allow(Charges::ApplyPayInAdvanceChargeModelService).to receive(:call)
          .with(metered_item:, aggregation_result:, properties: Hash)
          .and_return(charge_result)
      end

      it "creates an invoice from the contract billing context" do
        result = invoice_service.call

        expect(result).to be_success
        expect(result.invoice).to have_attributes(
          customer:,
          billing_entity:,
          currency: "EUR",
          purchase_order_number: "PO-CONTRACT-123",
          invoice_type: "contract"
        )
        expect(result.invoice.invoice_subscriptions).to be_empty
        expect(result.invoice.fees.sole).to have_attributes(subscription: nil, charge: nil, fee_type: "product")
      end

      context "when the contract plan has taxes" do
        let(:catalog_plan) { create(:catalog_plan, organization:) }
        let(:contract) { create(:contract, organization:, customer:, billing_entity:, catalog_plan:) }
        let(:plan_tax) { create(:tax, organization:, rate: 50) }

        before do
          create(:plan_applied_tax, organization:, plan: nil, catalog_plan:, tax: plan_tax)
          create(:customer_applied_tax, customer:, tax: create(:tax, organization:, rate: 10))
        end

        it "taxes the invoice with the plan taxes, not the customer's" do
          invoice = invoice_service.call.invoice

          expect(invoice.applied_taxes.sole).to have_attributes(tax: plan_tax, amount_cents: 5)
          expect(invoice).to have_attributes(
            fees_amount_cents: 10,
            taxes_amount_cents: 5, # 50% of 10 cents
            total_amount_cents: 15
          )
        end
      end

      context "with a contract wallet" do
        let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
        let(:customer) { create(:customer, organization:, currency: "EUR") }
        let(:wallet) { create(:catalog_wallet, organization:, customer:, contract:, currency: "EUR", balance_cents: 100) }

        before { create(:catalog_wallet_transaction, organization:, catalog_wallet: wallet, credit_amount_cents: 100) }

        context "when credit was taxed on purchase" do
          let(:wallet) do
            create(:catalog_wallet, organization:, customer:, contract:, currency: "EUR", balance_cents: 100, tax_application: "tax_on_purchase")
          end

          it "pays the instant fee without its usual two cents of tax" do
            expect(invoice_service.call.invoice.reload).to have_attributes(prepaid_credit_before_tax_amount_cents: 10,
              taxes_amount_cents: 0, prepaid_credit_amount_cents: 0, total_amount_cents: 0)
            expect(wallet.reload.balance_cents).to eq(100 - 10)
          end
        end

        it "pays the instant invoice from the contract wallet" do
          invoice = invoice_service.call.invoice

          expect(invoice).to have_attributes(
            prepaid_credit_after_tax_amount_cents: 10 + 2, # the fee and its 20% tax
            prepaid_credit_amount_cents: 0,
            total_amount_cents: 0,
            payment_status: "succeeded"
          )
          expect(wallet.reload.balance_cents).to eq(100 - 12)
        end
      end
      context "when the multi_connection flag is enabled" do
        let!(:gocardless) { create(:gocardless_customer, customer:, organization:, is_default: true) }
        let!(:xero) { create(:xero_customer, customer:, organization:, is_default: true) }

        before { organization.enable_feature_flag!(:multi_connection) }

        it "snapshots the customer connections on the invoice" do
          invoice = invoice_service.call.invoice

          expect(invoice.invoice_connections).to match_array([
            have_attributes(category: "payment", payment_provider_customer_id: gocardless.id, integration_customer_id: nil),
            have_attributes(category: "tax", payment_provider_customer_id: nil, integration_customer_id: nil),
            have_attributes(category: "accounting", payment_provider_customer_id: nil, integration_customer_id: xero.id),
            have_attributes(category: "crm", payment_provider_customer_id: nil, integration_customer_id: nil)
          ])
        end
      end

      context "with aggregation state" do
        let(:aggregation_result) do
          super().tap do |result|
            result.current_aggregation = 7
            result.max_aggregation = 10
          end
        end

        it "does not advance state or create another invoice on retry" do
          invoice_service.call

          expect { invoice_service.call }.to not_change(CachedAggregation, :count)
            .and not_change(Fee, :count)
            .and not_change(Invoice, :count)
        end

        context "when invoice calculation fails" do
          before do
            allow(Invoices::ComputeTaxesAndTotalsService).to receive(:call).and_raise("invoice failure")
          end

          it "rolls back the fees and aggregation state together" do
            expect(invoice_service.call).not_to be_success
            expect(CachedAggregation.where(contract:, product:)).to be_empty
            expect(Fee.where(contract:)).to be_empty
            expect(Invoice.where(customer:)).to be_empty
            expect(SendWebhookJob).not_to have_been_enqueued.with("fee.created", anything)
          end
        end
      end

      context "when the contract selects an invoice custom section" do
        let(:section) { create(:invoice_custom_section, organization:) }

        before do
          create(:contract_applied_invoice_custom_section, organization:, contract:, invoice_custom_section: section)
        end

        it "copies the contract's section onto the invoice" do
          invoice = invoice_service.call.invoice

          expect(invoice.applied_invoice_custom_sections.pluck(:code)).to eq([section.code])
        end
      end

      context "when the contract skips invoice custom sections" do
        let(:contract) do
          create(:contract, organization:, customer:, billing_entity:, skip_invoice_custom_sections: true)
        end
        let(:section) { create(:invoice_custom_section, organization:) }

        before do
          create(:billing_entity_applied_invoice_custom_section, organization:, billing_entity:, invoice_custom_section: section)
        end

        it "does not fall back to the billing entity's sections" do
          invoice = invoice_service.call.invoice

          expect(invoice.applied_invoice_custom_sections).to be_empty
        end
      end

      it "does not persist another invoice when the same product event is retried" do
        invoice_service.call
        result = nil

        expect { result = invoice_service.call }.not_to change(Invoice, :count)
        expect(result).not_to be_success
        expect(result.error.messages).to eq(pay_in_advance_event_transaction_id: ["pay_in_advance_fee_already_exists"])
        expect(Fee.where(pay_in_advance_event_transaction_id: event.transaction_id).count).to eq(1)
      end

      context "with a due contract wallet credit allocation" do
        let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
        let(:contract) do
          create(:contract, organization:, customer:, billing_entity:, started_at: Time.utc(2026, 3, 1))
        end
        let(:contract_rate_card) do
          create(:contract_rate_card, organization:, contract:, rate_card:, effective_date: Date.new(2026, 3, 1),
            billing_anchor_date: Date.new(2026, 3, 1))
        end
        let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, contract:) }
        let(:next_grant_at) { Time.utc(2026, 3, 1) }
        let(:credit_allocation) do
          create(:catalog_wallet_credit_allocation, catalog_wallet:, organization:, product:, credit_amount_cents: 10_000,
            next_grant_at:)
        end

        around { |example| travel_to(Time.utc(2026, 3, 1, 0, 5)) { example.run } }

        before do
          credit_allocation
          allow(CatalogWallets::SettleDueGrantsService).to receive(:call).and_call_original
          allow(Contracts::AdvanceStateLockService).to receive(:call).and_call_original
          allow(Invoices::CreateGeneratingService).to receive(:call).and_call_original
          allow(Sentry).to receive(:capture_exception)
        end

        it "settles the due grant before creating the invoice" do
          result = nil

          expect { result = invoice_service.call }.to change { catalog_wallet.reload.balance_cents }.by(10_000 - 12) # the grant less the invoice
          expect(result).to be_success
          expect(result.invoice).to have_attributes(
            invoice_type: "contract",
            prepaid_credit_after_tax_amount_cents: 10 + 2, # the fee and its 20% tax
            total_amount_cents: 0
          )
          expect(CatalogWalletTransaction.where(catalog_wallet:).order(:direction).pluck(:direction, :reason, :allocation_type))
            .to eq([%w[inbound credit_allocation billing_cycle], ["outbound", "invoice_application", nil]])
          expect(CatalogWalletTransaction.where(catalog_wallet:, allocation_type: "billing_cycle").sole).to have_attributes(
            status: "settled",
            credit_allocation:,
            credit_amount_cents: 10_000,
            source_cycle_started_at: Time.utc(2026, 3, 1)
          )
          expect(CatalogWallets::SettleDueGrantsService).to have_received(:call)
            .with(catalog_wallet:, timestamp: Time.current).ordered
          expect(Contracts::AdvanceStateLockService).to have_received(:call).ordered
          expect(Invoices::CreateGeneratingService).to have_received(:call).ordered
          expect(Sentry).not_to have_received(:capture_exception)
        end

        context "with another contract of the same customer" do
          let(:other_contract) { create(:contract, organization:, customer:, started_at: Time.utc(2026, 3, 1)) }
          let(:other_wallet) { create(:catalog_wallet, organization:, customer:, contract: other_contract) }
          let(:other_credit_allocation) do
            create(:catalog_wallet_credit_allocation, catalog_wallet: other_wallet, organization:, product:,
              credit_amount_cents: 10_000, next_grant_at: Time.utc(2026, 3, 1))
          end

          before do
            create(:contract_rate_card, organization:, contract: other_contract, rate_card:,
              effective_date: Date.new(2026, 3, 1), billing_anchor_date: Date.new(2026, 3, 1))
            other_credit_allocation
          end

          it "does not settle another contract's wallet of the same customer" do
            expect(invoice_service.call).to be_success
            expect(CatalogWalletTransaction.where(catalog_wallet:, allocation_type: "billing_cycle").sole).to have_attributes(
              status: "settled", source_cycle_started_at: Time.utc(2026, 3, 1)
            )
            expect(CatalogWalletTransaction.where(catalog_wallet: other_wallet)).to be_empty
            expect(other_credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 3, 1))
            expect(CatalogWallets::SettleDueGrantsService).not_to have_received(:call)
              .with(catalog_wallet: other_wallet, timestamp: anything)
          end
        end

        context "with two due wallets of the contract, the first one failing" do
          let(:catalog_wallet) do
            create(:catalog_wallet, id: "00000000-0000-0000-0000-000000000002", organization:, customer:, contract:)
          end
          let(:failing_wallet) do
            create(:catalog_wallet, id: "00000000-0000-0000-0000-000000000001", organization:, customer:, contract:)
          end
          let(:failing_credit_allocation) do
            create(:catalog_wallet_credit_allocation, catalog_wallet: failing_wallet, organization:, product:,
              credit_amount_cents: 5_000, next_grant_at: Time.utc(2026, 3, 1))
          end
          let(:first_failure) { BaseService::Result.new.lock_acquisition_failure!(message: "first wallet locked") }

          before do
            failing_credit_allocation
            allow(CatalogWallets::SettleDueGrantsService).to receive(:call)
              .with(catalog_wallet: failing_wallet, timestamp: anything).and_return(first_failure)
          end

          it "settles the wallets in id order and reports the failing one" do
            result = invoice_service.call

            expect(result).to be_success
            expect(result.invoice.invoice_type).to eq("contract")
            expect(CatalogWalletTransaction.where(catalog_wallet: failing_wallet)).to be_empty
            expect(CatalogWalletTransaction.where(catalog_wallet:, allocation_type: "billing_cycle").sole).to have_attributes(
              status: "settled", credit_amount_cents: 10_000, source_cycle_started_at: Time.utc(2026, 3, 1)
            )
            expect(CatalogWallets::SettleDueGrantsService).to have_received(:call)
              .with(catalog_wallet: failing_wallet, timestamp: Time.current).ordered
            expect(CatalogWallets::SettleDueGrantsService).to have_received(:call)
              .with(catalog_wallet:, timestamp: Time.current).ordered
            expect(Sentry).to have_received(:capture_exception).once
            expect(Sentry).to have_received(:capture_exception).with(
              first_failure.error,
              extra: {organization_id: organization.id, contract_id: contract.id, catalog_wallet_id: failing_wallet.id}
            )
          end
        end

        context "when the credit allocation is not due yet" do
          let(:next_grant_at) { Time.utc(2026, 3, 1, 0, 5, 1) }

          it "creates the invoice without settling the wallet" do
            result = invoice_service.call

            expect(result).to be_success
            expect(result.invoice.invoice_type).to eq("contract")
            expect(CatalogWallets::SettleDueGrantsService).not_to have_received(:call)
            expect(CatalogWalletTransaction.where(catalog_wallet:)).to be_empty
            expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 3, 1, 0, 5, 1))
          end
        end

        context "when the customer's wallet lock is held" do
          before { stub_const("Customers::LockService::ACQUIRE_LOCK_TIMEOUT", 0.seconds) }

          around do |test|
            with_advisory_lock("customer-#{customer.id}-catalog_wallet", lock_released_after: 2.seconds) do
              test.run
            end
          end

          it "reports the failed settle then raises the lock error of the invoice payment" do
            expect { invoice_service.call }.to raise_error(BaseLockService::FailedToAcquireLock)
            expect(customer.invoices).to be_empty
            expect(CatalogWalletTransaction.where(catalog_wallet:)).to be_empty
            expect(Sentry).to have_received(:capture_exception).with(
              an_instance_of(BaseService::LockAcquisitionFailure),
              extra: {organization_id: organization.id, contract_id: contract.id, catalog_wallet_id: catalog_wallet.id}
            )
          end
        end

        context "without the catalog_wallets flag" do
          let(:organization) { create(:organization, feature_flags: %w[product_catalog]) }

          it "creates the invoice without settling the grant" do
            result = invoice_service.call

            expect(result).to be_success
            expect(result.invoice.invoice_type).to eq("contract")
            expect(CatalogWalletTransaction.where(catalog_wallet:)).to be_empty
            expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 3, 1))
            expect(CatalogWallets::SettleDueGrantsService).not_to have_received(:call)
          end
        end
      end
    end

    context "with a due contract wallet credit allocation of the customer" do
      let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
      let(:contract) { create(:contract, organization:, customer:, started_at: Time.utc(2026, 3, 1)) }
      let(:product) { create(:product, organization:) }
      let(:rate_card) { create(:rate_card, organization:, product:) }
      let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, contract:) }
      let(:credit_allocation) do
        create(:catalog_wallet_credit_allocation, catalog_wallet:, organization:, product:, credit_amount_cents: 10_000,
          next_grant_at: Time.utc(2026, 3, 1))
      end

      around { |example| travel_to(Time.utc(2026, 3, 1, 0, 5)) { example.run } }

      before do
        create(:contract_rate_card, organization:, contract:, rate_card:, effective_date: Date.new(2026, 3, 1),
          billing_anchor_date: Date.new(2026, 3, 1))
        create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 3, 1))
        credit_allocation
      end

      it "creates the subscription invoice without settling the grant" do
        result = invoice_service.call

        expect(result).to be_success
        expect(result.invoice.invoice_type).to eq("subscription")
        expect(CatalogWalletTransaction.where(catalog_wallet:)).to be_empty
        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 3, 1))
      end
    end

    context "when two events of the same contract product are priced at once", transaction: false do
      let(:billable_metric) { create(:unique_count_billable_metric, organization:, field_name: "user_id") }
      let(:contract) { create(:contract, organization:, customer:, billing_entity:) }
      let(:product) { create(:product, :metered, organization:, billable_metric:) }
      let(:rate_card) { create(:rate_card, :advance, organization:, product:) }
      let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:, rate_card:) }
      let(:billing_segment) do
        create(:billing_segment, organization:, customer:, contract:, contract_rate_card:, currency: "EUR",
          rate_properties: {"amount" => "10"})
      end
      let(:billing_context) { Billing::Context.from(contract:) }
      let(:metered_items) do
        %w[user_1 user_2].map do |user_id|
          source = create(:event, organization_id: organization.id, external_subscription_id: contract.external_id,
            external_customer_id: customer.external_id, code: billable_metric.code,
            timestamp: billing_segment.started_at, properties: {"user_id" => user_id})
          Fees::ChargeService::MeteredItem.from_billing_segment(billing_segment:, event: Events::CommonFactory.new_instance(source:))
        end
      end
      let(:both_priced) { Concurrent::CountDownLatch.new(2) }

      before do
        metered_items
        allow(Charges::PayInAdvanceAggregationService).to receive(:call).and_call_original
        allow(Charges::ApplyPayInAdvanceChargeModelService).to receive(:call).and_call_original

        # Holds each fee between pricing and saving, so both read the state before either writes it.
        allow(Fees::CreatePayInAdvanceService).to receive(:call!).and_wrap_original do |method, **kwargs|
          method.call(**kwargs).tap do
            both_priced.count_down
            both_priced.wait(1)
          end
        end
      end

      it "counts both events in the persisted state" do
        metered_items.map { |metered_item|
          Thread.new { described_class.call(metered_item:, billing_context:, timestamp: metered_item.event.timestamp.to_i) }
        }.each(&:join)

        expect(Fee.where(contract:).count).to eq(2)
        expect(CachedAggregation.where(contract:, product:).maximum(:current_aggregation)).to eq(2)
      end
    end

    context "with billing entity resolution" do
      it "stamps the customer's billing_entity when subscription has none" do
        invoice = invoice_service.call.invoice

        expect(invoice.billing_entity).to eq(customer.billing_entity)
      end

      context "when subscription has its own billing_entity" do
        let(:other_billing_entity) { create(:billing_entity, organization:) }

        before { subscription.update!(billing_entity: other_billing_entity) }

        it "stamps the subscription's billing_entity on the invoice" do
          invoice = invoice_service.call.invoice

          expect(invoice.billing_entity).to eq(other_billing_entity)
        end
      end
    end

    context "when the event subscription has a purchase order number" do
      let(:subscription) do
        create(:subscription, customer:, plan:, purchase_order_number: "PO-SUB-123")
      end

      it "copies it to the invoice" do
        invoice = invoice_service.call.invoice

        expect(invoice.purchase_order_number).to eq("PO-SUB-123")
      end
    end

    context "with connections" do
      let(:gocardless) { create(:gocardless_customer, customer:, organization:) }
      let!(:xero) { create(:xero_customer, customer:, organization:, is_default: true) }

      before do
        create(:billing_object_connection, owner: subscription, organization:, category: :payment,
          behavior: :specific, payment_provider_customer: gocardless)
        create(:billing_object_connection, owner: subscription, organization:, category: :tax, behavior: :skip)
      end

      context "when the multi_connection flag is enabled" do
        before { organization.enable_feature_flag!(:multi_connection) }

        it "snapshots the subscription connections on the invoice" do
          invoice = invoice_service.call.invoice

          expect(invoice.invoice_connections).to match_array([
            have_attributes(category: "payment", payment_provider_customer_id: gocardless.id, integration_customer_id: nil),
            have_attributes(category: "tax", payment_provider_customer_id: nil, integration_customer_id: nil),
            have_attributes(category: "accounting", payment_provider_customer_id: nil, integration_customer_id: xero.id),
            have_attributes(category: "crm", payment_provider_customer_id: nil, integration_customer_id: nil)
          ])
        end
      end

      context "when the multi_connection flag is disabled" do
        it "snapshots no connection" do
          invoice = invoice_service.call.invoice

          expect(invoice.invoice_connections).to be_empty
        end
      end
    end

    context "when the subscription has its own payment term" do
      let(:customer) { create(:customer, organization:, payment_term: {"term_type" => "net", "days" => 30}) }
      let(:subscription) do
        create(:subscription, customer:, plan:, payment_term: {"term_type" => "net", "days" => 45})
      end

      it "snapshots the subscription term instead of the customer's" do
        invoice = invoice_service.call.invoice

        expect(invoice.payment_term).to eq("term_type" => "net", "days" => 45)
        expect(invoice.payment_term_source).to eq("subscription")
      end
    end

    context "when only the billing entities have a payment term" do
      let(:other_billing_entity) do
        create(:billing_entity, organization:, payment_term: {"term_type" => "end_of_month"})
      end

      before do
        customer.billing_entity.update!(payment_term: {"term_type" => "net", "days" => 30})
        subscription.update!(billing_entity: other_billing_entity)
      end

      it "snapshots the term of the billing entity issuing the invoice" do
        invoice = invoice_service.call.invoice

        expect(invoice.payment_term).to eq("term_type" => "end_of_month")
        expect(invoice.payment_term_source).to eq("billing_entity")
      end
    end

    it "creates a payment" do
      allow(Invoices::Payments::CreateService).to receive(:call_async)

      invoice_service.call

      expect(Invoices::Payments::CreateService).to have_received(:call_async)
    end

    it "enqueues a SendWebhookJob for the invoice" do
      expect do
        invoice_service.call
      end.to have_enqueued_job(SendWebhookJob).with("invoice.created", Invoice)
    end

    it_behaves_like "publishes a finalized invoice", webhook: "invoice.created" do
      let(:publish_call) { invoice_service.call }
    end

    it "enqueues a SendWebhookJob for the fees" do
      expect do
        invoice_service.call
      end.to have_enqueued_job(SendWebhookJob).with("fee.created", Fee)
    end

    it "produces an activity log" do
      invoice = described_class.call(metered_item:, billing_context:, timestamp: timestamp.to_i).invoice

      expect(Utils::ActivityLog).to have_produced("invoice.created").with(invoice)
    end

    context "when the subscription has its own billing entity (different from the customer's)" do
      let(:customer_billing_entity) { create(:billing_entity, organization:, code: "acme_us") }
      let(:subscription_billing_entity) { create(:billing_entity, organization:, code: "acme_eu") }
      let(:customer) { create(:customer, organization:, billing_entity: customer_billing_entity) }
      let(:subscription) { create(:subscription, customer:, plan:, billing_entity: subscription_billing_entity) }

      it "stamps the invoice with the subscription's billing entity, not the customer's" do
        result = invoice_service.call

        expect(result).to be_success
        expect(result.invoice.billing_entity_id).to eq(subscription_billing_entity.id)
        expect(result.invoice.billing_entity_id).not_to eq(customer_billing_entity.id)
      end
    end

    context "when the subscription has no explicit billing entity" do
      let(:customer_billing_entity) { create(:billing_entity, organization:, code: "acme_us") }
      let(:customer) { create(:customer, organization:, billing_entity: customer_billing_entity) }
      let(:subscription) { create(:subscription, customer:, plan:, billing_entity: nil) }

      it "falls back to the customer's billing entity" do
        result = invoice_service.call

        expect(result).to be_success
        expect(result.invoice.billing_entity_id).to eq(customer_billing_entity.id)
      end
    end

    it "enqueues GenerateDocumentsJob with email false" do
      expect do
        invoice_service.call
      end.to have_enqueued_job(Invoices::GenerateDocumentsJob).with(hash_including(notify: false))
    end

    context "with lago_premium", :premium do
      it "enqueues GenerateDocumentsJob with email true" do
        expect do
          invoice_service.call
        end.to have_enqueued_job(Invoices::GenerateDocumentsJob).with(hash_including(notify: true))
      end

      context "when organization does not have right email settings" do
        let(:email_settings) { [] }

        it "enqueues GenerateDocumentsJob with email false" do
          expect do
            invoice_service.call
          end.to have_enqueued_job(Invoices::GenerateDocumentsJob).with(hash_including(notify: false))
        end
      end
    end

    context "with customer timezone" do
      let(:customer) { create(:customer, organization:, timezone: "America/Los_Angeles") }
      let(:timestamp) { DateTime.parse("2022-11-25 01:00:00") }

      it "assigns the issuing date in the customer timezone" do
        result = invoice_service.call

        expect(result.invoice.issuing_date.to_s).to eq("2022-11-24")
        expect(result.invoice.payment_due_date.to_s).to eq("2022-11-24")
      end
    end

    context "when there is tax provider integration" do
      let(:integration) { create(:anrok_integration, organization:) }
      let(:integration_customer) { create(:anrok_customer, integration:, customer:) }
      let(:response) { instance_double(Net::HTTPOK) }
      let(:lago_client) { instance_double(LagoHttpClient::Client) }
      let(:endpoint) { "https://api.nango.dev/action/trigger" }
      let(:body) do
        p = Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/success_response.json")
        File.read(p)
      end
      let(:integration_collection_mapping) do
        create(
          :netsuite_collection_mapping,
          integration:,
          mapping_type: :fallback_item,
          settings: {external_id: "1", external_account_code: "11", external_name: ""}
        )
      end

      before do
        integration_collection_mapping
        integration_customer

        allow(LagoHttpClient::Client).to receive(:new)
          .with(endpoint, retries_on: [OpenSSL::SSL::SSLError])
          .and_return(lago_client)
        allow(lago_client).to receive(:post_with_response).and_return(response)
        allow(response).to receive(:body).and_return(body)
        allow_any_instance_of(Fee).to receive(:id).and_return("lago_fee_id") # rubocop:disable RSpec/AnyInstance
      end

      it "creates a pending invoice for async tax resolution" do
        result = invoice_service.call

        expect(result).to be_success

        expect(result.invoice.status).to eq("pending")
        expect(result.invoice.tax_status).to eq("pending")
        expect(result.invoice.fees_amount_cents).to eq(10)
      end

      it "enqueues fee webhooks but not invoice webhooks" do
        invoice_service.call

        expect(SendWebhookJob).to have_been_enqueued.with("fee.created", anything).once
        expect(SendWebhookJob).not_to have_been_enqueued.with("invoice.created", anything)
      end

      context "with custom sections applied at the billing entity level" do
        let(:custom_section) { create(:invoice_custom_section, organization:) }

        before do
          create(:billing_entity_applied_invoice_custom_section, organization:, billing_entity:, invoice_custom_section: custom_section)
        end

        it "applies the custom sections even though tax resolution is deferred" do
          result = invoice_service.call

          expect(result).to be_success
          expect(result.invoice.status).to eq("pending")
          expect(result.invoice.applied_invoice_custom_sections.pluck(:code)).to eq([custom_section.code])
        end
      end
    end

    context "with grace period" do
      let(:customer) { create(:customer, organization:, invoice_grace_period: 3) }
      let(:timestamp) { DateTime.parse("2022-11-25 08:00:00") }

      it "assigns the correct issuing date" do
        result = invoice_service.call

        expect(result.invoice.issuing_date.to_s).to eq("2022-11-25")
      end
    end

    context "when customer has wallet with positive balance" do
      before { create(:wallet, :with_inbound_transaction, customer:, balance_cents: 100, credits_balance: 100) }

      it "uses the prepaid credits" do
        allow(Credits::AppliedPrepaidCreditsService).to receive(:call).and_call_original

        result = invoice_service.call

        expect(result).to be_success
        expect(result.invoice.total_amount_cents).to eq(0)
        expect(result.invoice.prepaid_credit_amount_cents).to eq(12)

        expect(Credits::AppliedPrepaidCreditsService).to have_received(:call).with(
          invoice: result.invoice
        )
      end
    end

    context "when invoice total amount cents is zero" do
      before { create(:credit_note, customer:) }

      it "does not call apply prepaid credits service" do
        allow(Credits::AppliedPrepaidCreditsService).to receive(:call).and_call_original

        result = invoice_service.call

        expect(result).to be_success
        expect(result.invoice.total_amount_cents).to eq(0)
        expect(result.invoice.prepaid_credit_amount_cents).to eq(0)

        expect(Credits::AppliedPrepaidCreditsService).not_to have_received(:call)
      end
    end

    context "when the charge is worth zero and the customer skips zero amount invoices" do
      let(:charge_result) do
        Charges::ApplyPayInAdvanceChargeModelService::Result.new.tap do |result|
          result.amount = 0
          result.precise_amount = 0.0
          result.unit_amount = 0
          result.count = 1
          result.units = 9
          result.amount_details = {}
        end
      end

      before do
        customer.update!(finalize_zero_amount_invoice: :skip)
        allow(Invoices::Payments::CreateService).to receive(:call_async)
      end

      it "closes the invoice, enqueues no webhook and no documents job, and requests no payment" do
        result = invoice_service.call

        expect(result.invoice).to be_closed
        expect(SendWebhookJob).not_to have_been_enqueued.with("invoice.created", Invoice)
        expect(Invoices::GenerateDocumentsJob).not_to have_been_enqueued
        expect(Invoices::Payments::CreateService).not_to have_received(:call_async)
      end
    end

    context "with a coupon" do
      let(:applied_coupon) { create(:applied_coupon, customer:, coupon: create(:coupon, organization:), amount_cents: 3, amount_currency: "EUR") }

      before { applied_coupon }

      it "applies the coupon before taxes" do
        result = invoice_service.call

        expect(result).to be_success
        invoice = result.invoice.reload
        expect(invoice).to have_attributes(
          fees_amount_cents: 10,
          coupons_amount_cents: 3, # whole coupon of 3
          sub_total_excluding_taxes_amount_cents: 7, # 10 fee - 3 coupon
          taxes_amount_cents: 1, # 20 % of (10 fee - 3 coupon) = 1.4, rounded
          sub_total_including_taxes_amount_cents: 8, # 7 + 1 tax
          credit_notes_amount_cents: 0,
          prepaid_credit_amount_cents: 0,
          total_amount_cents: 8, # 7 + 1 tax
          payment_status: "pending",
          status: "finalized"
        )
        expect(applied_coupon.reload.status).to eq("terminated")
        expect(invoice.credits.coupon_kind.sole.amount_cents).to eq(3)
      end
    end

    context "with a coupon and a wallet" do
      let(:applied_coupon) { create(:applied_coupon, customer:, coupon: create(:coupon, organization:), amount_cents: 3, amount_currency: "EUR") }
      let(:wallet) { create(:wallet, :with_inbound_transaction, customer:, balance_cents: 100, credits_balance: 100) }

      before do
        applied_coupon
        wallet
      end

      it "pays the total after coupon and taxes with the wallet" do
        result = invoice_service.call

        expect(result).to be_success
        invoice = result.invoice.reload
        expect(invoice).to have_attributes(
          fees_amount_cents: 10,
          coupons_amount_cents: 3, # whole coupon of 3
          sub_total_excluding_taxes_amount_cents: 7, # 10 fee - 3 coupon
          taxes_amount_cents: 1, # 20 % of (10 fee - 3 coupon) = 1.4, rounded
          sub_total_including_taxes_amount_cents: 8, # 7 + 1 tax
          credit_notes_amount_cents: 0,
          prepaid_credit_amount_cents: 8, # whole total of 8 taken from the wallet
          total_amount_cents: 0, # 8 - 8 wallet
          payment_status: "succeeded",
          status: "finalized"
        )
        expect(applied_coupon.reload.status).to eq("terminated")
        expect(invoice.credits.coupon_kind.sole.amount_cents).to eq(3)
        expect(wallet.reload.balance_cents).to eq(92) # 100 - 8
      end
    end

    context "with a coupon larger than the fee" do
      let(:applied_coupon) { create(:applied_coupon, customer:, coupon: create(:coupon, organization:), amount_cents: 50, amount_currency: "EUR") }
      let(:wallet) { create(:wallet, :with_inbound_transaction, customer:, balance_cents: 100, credits_balance: 100) }

      before do
        applied_coupon
        wallet
      end

      it "caps the coupon at the fee and leaves the wallet unused" do
        result = invoice_service.call

        expect(result).to be_success
        invoice = result.invoice.reload
        expect(invoice).to have_attributes(
          fees_amount_cents: 10,
          coupons_amount_cents: 10, # 50 coupon capped at the 10 fee
          sub_total_excluding_taxes_amount_cents: 0, # 10 fee - 10 coupon
          taxes_amount_cents: 0, # 20 % of 0
          sub_total_including_taxes_amount_cents: 0,
          credit_notes_amount_cents: 0,
          prepaid_credit_amount_cents: 0,
          total_amount_cents: 0,
          payment_status: "succeeded",
          status: "finalized"
        )
        expect(applied_coupon.reload.status).to eq("active") # 50 - 10 = 40 cents remain
        expect(invoice.credits.coupon_kind.sole.amount_cents).to eq(10)
        expect(wallet.reload.balance_cents).to eq(100)
      end
    end

    context "with a coupon, a credit note and a wallet" do
      let(:applied_coupon) { create(:applied_coupon, customer:, coupon: create(:coupon, organization:), amount_cents: 3, amount_currency: "EUR") }
      let(:credit_note) { create(:credit_note, customer:, invoice: create(:invoice, organization:, customer:, invoice_type: :one_off), credit_amount_cents: 5, balance_amount_cents: 5) }
      let(:wallet) { create(:wallet, :with_inbound_transaction, customer:, balance_cents: 100, credits_balance: 100) }

      before do
        applied_coupon
        credit_note
        wallet
      end

      it "applies the credit note before the prepaid credits" do
        result = invoice_service.call

        expect(result).to be_success
        invoice = result.invoice.reload
        expect(invoice).to have_attributes(
          fees_amount_cents: 10,
          coupons_amount_cents: 3, # whole coupon of 3
          sub_total_excluding_taxes_amount_cents: 7, # 10 fee - 3 coupon
          taxes_amount_cents: 1, # 20 % of (10 fee - 3 coupon) = 1.4, rounded
          sub_total_including_taxes_amount_cents: 8, # 7 + 1 tax
          credit_notes_amount_cents: 5, # whole balance of 5
          prepaid_credit_amount_cents: 3, # 8 - 5 credit note
          total_amount_cents: 0, # 8 - 5 credit note - 3 wallet
          payment_status: "succeeded",
          status: "finalized"
        )
        expect(applied_coupon.reload.status).to eq("terminated")
        expect(invoice.credits.coupon_kind.sole.amount_cents).to eq(3)
        expect(credit_note.reload.balance_amount_cents).to eq(0) # 5 - 5
        expect(wallet.reload.balance_cents).to eq(97) # 100 - 3
      end
    end

    it_behaves_like "applies invoice_custom_sections" do
      let(:service_call) { invoice_service.call }
    end

    it_behaves_like "applies invoice_custom_sections from resource" do
      let(:service_call) { invoice_service.call }
      let(:resource_with_custom_section) { subscription }
      let(:applied_section_factory) { :subscription_applied_invoice_custom_section }
      let(:resource_association_key) { :subscription }
    end

    context "when an error occurs" do
      context "with a stale object error" do
        before do
          create(:wallet, customer:, balance_cents: 100)
        end

        it "propagates the error" do
          allow_any_instance_of(Credits::AppliedPrepaidCreditsService) # rubocop:disable RSpec/AnyInstance
            .to receive(:call).and_raise(ActiveRecord::StaleObjectError)

          expect { invoice_service.call }.to raise_error(ActiveRecord::StaleObjectError)
        end
      end

      context "with a failed to acquire lock error" do
        it "propagates the error" do
          allow_any_instance_of(Credits::AppliedPrepaidCreditsService) # rubocop:disable RSpec/AnyInstance
            .to receive(:call).and_raise(BaseLockService::FailedToAcquireLock)

          expect { invoice_service.call }.to raise_error(BaseLockService::FailedToAcquireLock)
        end
      end

      context "with a sequence error" do
        it "propagates the error" do
          allow_any_instance_of(Invoice) # rubocop:disable RSpec/AnyInstance
            .to receive(:save!).and_raise(Sequenced::SequenceError)

          expect { invoice_service.call }.to raise_error(Sequenced::SequenceError)
        end
      end
    end
  end
end
