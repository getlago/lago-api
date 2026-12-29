# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::ProgressiveBilling::UsageThresholdService, transaction: false do
  subject(:create_service) { described_class.new(sorted_usage_thresholds:, lifetime_usage:, timestamp:) }

  let(:sorted_usage_thresholds) { [create(:usage_threshold, plan:)] }
  let(:plan) { create(:plan) }
  let(:organization) { plan.organization }
  let(:billing_entity) { customer.billing_entity }
  let(:customer) { create(:customer, organization:) }
  let(:subscription) { create(:subscription, plan:, customer:, started_at: timestamp - 1.week) }
  let(:lifetime_usage) { create(:lifetime_usage, subscription:, organization:) }

  let(:timestamp) { Time.zone.parse(Date.current.strftime("%Y-%m-%d 10:00:00")) }

  let(:tax) { create(:tax, :applied_to_billing_entity, organization:, rate: 20) }
  let(:billable_metric) { create(:sum_billable_metric, organization:, field_name: "value") }
  let(:charge) { create(:standard_charge, plan:, billable_metric:, properties: {amount: "1"}) }

  let(:event) do
    create(
      :event,
      organization_id: organization.id,
      external_subscription_id: subscription.external_id,
      code: billable_metric.code,
      properties: {billable_metric.field_name => 1},
      timestamp: timestamp - 1.hour
    )
  end

  before do
    tax
    charge
    event
  end

  describe "#call" do
    it "creates a progressive billing invoice" do
      result = create_service.call

      expect(result).to be_success
      expect(result.invoice).to be_present

      invoice = result.invoice
      amount_cents = 100

      expect(invoice).to be_persisted
      expect(invoice).to have_attributes(
        organization: organization,
        customer: customer,
        currency: plan.amount_currency,
        status: "finalized",
        invoice_type: "progressive_billing",
        fees_amount_cents: amount_cents,
        taxes_amount_cents: amount_cents * tax.rate / 100,
        total_amount_cents: amount_cents * (1 + tax.rate / 100)
      )

      expect(invoice.invoice_subscriptions.count).to eq(1)
      expect(invoice.fees.count).to eq(1)
      expect(invoice.applied_usage_thresholds.count).to eq(1)
      expect(invoice.progressive_billing_trigger).to eq("usage_threshold")

      expect(invoice.applied_usage_thresholds.first.lifetime_usage_amount_cents)
        .to eq(lifetime_usage.total_amount_cents)
    end

    context "when another progressive billing invoice of the subscription holds its lock" do
      before { stub_const("Subscriptions::LockService::ACQUIRE_LOCK_TIMEOUT", 0) }

      it "fails to acquire the lock and creates no invoice" do
        with_advisory_lock("subscription-#{subscription.id}", lock_released_after: 2.seconds) do
          expect { create_service.call }.to raise_error(BaseLockService::FailedToAcquireLock)
        end

        expect(customer.invoices).to be_empty
      end
    end

    it "makes sure that only 1 invoice is generated for a given threshold" do
      result = create_service.call
      expect(result).to be_success

      result2 = create_service.call
      expect(result2).not_to be_success
    end

    context "with billing entity resolution" do
      it "stamps the customer's billing_entity when subscription has none" do
        invoice = create_service.call.invoice

        expect(invoice.billing_entity).to eq(customer.billing_entity)
      end

      context "when subscription has its own billing_entity" do
        let(:other_billing_entity) { create(:billing_entity, organization:) }

        before { subscription.update!(billing_entity: other_billing_entity) }

        it "stamps the subscription's billing_entity on the invoice" do
          invoice = create_service.call.invoice

          expect(invoice.billing_entity).to eq(other_billing_entity)
        end
      end
    end

    context "when the subscription has a purchase order number" do
      let(:subscription) do
        create(
          :subscription,
          plan:,
          customer:,
          started_at: timestamp - 1.week,
          purchase_order_number: "PO-SUB-123"
        )
      end

      it "copies it to the invoice" do
        invoice = create_service.call.invoice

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
          invoice = create_service.call.invoice

          expect(invoice.invoice_connections).to match_array([
            have_attributes(category: "payment", payment_provider_customer_id: gocardless.id, integration_customer_id: nil),
            have_attributes(category: "accounting", payment_provider_customer_id: nil, integration_customer_id: xero.id)
          ])
        end
      end

      context "when the multi_connection flag is disabled" do
        it "snapshots no connection" do
          invoice = create_service.call.invoice

          expect(invoice.invoice_connections).to be_empty
        end
      end
    end

    context "when the subscription has its own payment term" do
      let(:customer) { create(:customer, organization:, payment_term: {"term_type" => "net", "days" => 30}) }
      let(:subscription) do
        create(:subscription, plan:, customer:, started_at: timestamp - 1.week, payment_term: {"term_type" => "net", "days" => 45})
      end

      it "snapshots the subscription term instead of the customer's" do
        invoice = create_service.call.invoice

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
        invoice = create_service.call.invoice

        expect(invoice.payment_term).to eq("term_type" => "end_of_month")
        expect(invoice.payment_term_source).to eq("billing_entity")
      end
    end

    context "when there is tax provider integration" do
      let(:integration) { create(:anrok_integration, organization:) }
      let(:integration_customer) { create(:anrok_customer, integration:, customer:) }

      before do
        integration_customer
      end

      context "when taxes are unknown" do
        it "keeps the tax status as pending" do
          result = create_service.call

          expect(result).to be_success

          invoice = customer.invoices.order(created_at: :desc).first
          expect(invoice.status).to eq("pending")
          expect(invoice.tax_status).to eq("pending")
          expect(invoice.error_details.count).to eq(0)
        end
      end
    end

    context "with multiple thresholds" do
      let(:sorted_usage_thresholds) do
        [
          create(:usage_threshold, plan:, amount_cents: 1000),
          create(:usage_threshold, plan:, amount_cents: 2500)
        ]
      end

      it "creates a progressive billing invoice" do
        result = create_service.call

        expect(result).to be_success
        expect(result.invoice).to be_present

        invoice = result.invoice
        amount_cents = 100

        expect(invoice).to be_persisted
        expect(invoice).to have_attributes(
          organization: organization,
          customer: customer,
          currency: plan.amount_currency,
          status: "finalized",
          invoice_type: "progressive_billing",
          fees_amount_cents: amount_cents,
          taxes_amount_cents: amount_cents * tax.rate / 100,
          total_amount_cents: amount_cents * (1 + tax.rate / 100)
        )

        expect(invoice.invoice_subscriptions.count).to eq(1)
        expect(invoice.fees.count).to eq(1)
        expect(invoice.applied_usage_thresholds.count).to eq(2)
      end
    end

    context "when usage threshold belongs to subscription" do
      let(:sorted_usage_thresholds) { [create(:usage_threshold, :for_subscription, subscription:)] }

      it "creates a progressive billing invoice" do
        result = create_service.call

        expect(result).to be_success
        expect(result.invoice).to be_present

        invoice = result.invoice
        amount_cents = 100

        expect(invoice).to have_attributes(
          organization: organization,
          customer: customer,
          currency: plan.amount_currency,
          status: "finalized",
          invoice_type: "progressive_billing",
          fees_amount_cents: amount_cents
        )
      end
    end

    context "when threshold was already billed" do
      before do
        invoice = create(
          :invoice,
          :with_subscriptions,
          organization:,
          customer:,
          status: "finalized",
          invoice_type: :progressive_billing,
          fees_amount_cents: 20,
          subscriptions: [subscription],
          issuing_date: timestamp - 1.day
        )

        create(
          :charge_fee,
          charge:,
          invoice:,
          amount_cents: 20
        )
        invoice.invoice_subscriptions.first.update!(
          charges_from_datetime: invoice.issuing_date - 2.weeks,
          charges_to_datetime: invoice.issuing_date + 2.weeks,
          timestamp: invoice.issuing_date
        )
      end

      it "creates a progressive billing invoice" do
        result = create_service.call

        expect(result).to be_success
        expect(result.invoice).to be_present

        invoice = result.invoice
        amount_cents = 100

        expect(invoice).to be_persisted
        expect(invoice).to have_attributes(
          organization: organization,
          customer: customer,
          currency: plan.amount_currency,
          status: "finalized",
          invoice_type: "progressive_billing",
          fees_amount_cents: amount_cents,
          taxes_amount_cents: (amount_cents - 20) * tax.rate / 100,
          total_amount_cents: (amount_cents - 20) * (1 + tax.rate / 100)
        )

        expect(invoice.invoice_subscriptions.count).to eq(1)
        expect(invoice.credits.count).to eq(1)
        expect(invoice.fees.count).to eq(1)
      end

      context "with a coupon larger than what the progressive billing credit leaves" do
        let(:applied_coupon) { create(:applied_coupon, customer:, coupon: create(:coupon, organization:), amount_cents: 90, amount_currency: "EUR") }

        before { applied_coupon }

        it "caps the coupon at what the progressive billing credit leaves" do
          result = create_service.call

          expect(result).to be_success
          invoice = result.invoice.reload
          expect(invoice).to have_attributes(
            fees_amount_cents: 100,
            progressive_billing_credit_amount_cents: 20,
            coupons_amount_cents: 80, # 100 - 20, less than the coupon of 90
            sub_total_excluding_taxes_amount_cents: 0, # 100 - 20 - 80
            taxes_amount_cents: 0,
            total_amount_cents: 0,
            payment_status: "succeeded",
            status: "finalized"
          )
          expect(invoice.fees.sole).to have_attributes(
            progressive_billing_credit_amount_cents: 20,
            precise_coupons_amount_cents: 100 # 20 progressive billing credit + 80 coupon
          )
          expect(applied_coupon.reload.status).to eq("active") # 10 left of 90
        end
      end

      context "with a coupon smaller than what the progressive billing credit leaves" do
        let(:applied_coupon) { create(:applied_coupon, customer:, coupon: create(:coupon, organization:), amount_cents: 30, amount_currency: "EUR") }

        before { applied_coupon }

        it "adds the coupon to the progressive billing credit and taxes what is left" do
          result = create_service.call

          expect(result).to be_success
          invoice = result.invoice.reload
          expect(invoice).to have_attributes(
            fees_amount_cents: 100,
            progressive_billing_credit_amount_cents: 20,
            coupons_amount_cents: 30,
            sub_total_excluding_taxes_amount_cents: 50, # 100 - 20 - 30
            taxes_amount_cents: 10, # 20 % of 50
            total_amount_cents: 60, # 50 + 10
            payment_status: "pending",
            status: "finalized"
          )
          expect(invoice.fees.sole).to have_attributes(
            progressive_billing_credit_amount_cents: 20,
            precise_coupons_amount_cents: 50, # 20 progressive billing credit + 30 * (100 - 20) / 80 coupon
            taxes_amount_cents: 10 # 20 % of (100 - 50)
          )
          expect(applied_coupon.reload.status).to eq("terminated")
        end
      end
    end

    it "enqueues a SendWebhookJob" do
      expect { create_service.call }.to have_enqueued_job(SendWebhookJob)
    end

    it_behaves_like "publishes a finalized invoice", webhook: "invoice.created", order: :payment_last do
      let(:publish_call) { create_service.call }
    end

    it "enqueue an GenerateDocumentsJob with email false" do
      expect { create_service.call }
        .to have_enqueued_job(Invoices::GenerateDocumentsJob).with(hash_including(notify: false))
    end

    it "produces an activity log" do
      invoice = described_class.call(sorted_usage_thresholds:, lifetime_usage:, timestamp:).invoice

      expect(Utils::ActivityLog).to have_produced("invoice.created").with(invoice)
    end

    context "when the subscription overrides the plan's currency" do
      let(:organization) { create(:organization) }
      let(:plan) { create(:plan, organization:, amount_currency: "USD") }
      let(:override_plan) { create(:plan, organization:, parent: plan, amount_currency: "EUR") }
      let(:subscription) { create(:subscription, plan: override_plan, customer:, started_at: timestamp - 1.week) }

      it "uses the subscription's plan currency, not the threshold's parent-plan currency" do
        result = create_service.call

        expect(result).to be_success
        expect(result.invoice.currency).to eq("EUR")
      end
    end

    context "with lago_premium", :premium do
      it "enqueues an GenerateDocumentsJob with email true" do
        expect { create_service.call }
          .to have_enqueued_job(Invoices::GenerateDocumentsJob).with(hash_including(notify: true))
      end

      context "when organization does not have right email settings" do
        before { subscription.billing_entity.update!(email_settings: []) }

        it "enqueue an GenerateDocumentsJob with email false" do
          expect { create_service.call }
            .to have_enqueued_job(Invoices::GenerateDocumentsJob).with(hash_including(notify: false))
        end
      end
    end

    it "creates a payment" do
      allow(Invoices::Payments::CreateService).to receive(:call_async)

      create_service.call

      expect(Invoices::Payments::CreateService).to have_received(:call_async)
    end

    it_behaves_like "syncs invoice" do
      let(:service_call) { create_service.call }
    end

    it_behaves_like "applies invoice_custom_sections" do
      let(:service_call) { create_service.call }
    end

    context "with a coupon" do
      let(:applied_coupon) { create(:applied_coupon, customer:, coupon: create(:coupon, organization:), amount_cents: 10, amount_currency: "EUR") }

      before { applied_coupon }

      it "applies the coupon before taxes" do
        result = create_service.call

        expect(result).to be_success
        invoice = result.invoice.reload
        expect(invoice).to have_attributes(
          fees_amount_cents: 100,
          coupons_amount_cents: 10, # whole coupon of 10
          sub_total_excluding_taxes_amount_cents: 90, # 100 fee - 10 coupon
          taxes_amount_cents: 18, # 20 % of (100 fee - 10 coupon)
          sub_total_including_taxes_amount_cents: 108, # 90 + 18 tax
          credit_notes_amount_cents: 0,
          prepaid_credit_amount_cents: 0,
          total_amount_cents: 108, # 90 + 18 tax
          payment_status: "pending",
          status: "finalized"
        )
        expect(applied_coupon.reload.status).to eq("terminated")
        expect(invoice.credits.coupon_kind.sole.amount_cents).to eq(10)
      end
    end

    context "with a credit note" do
      let(:credit_note) { create(:credit_note, customer:, invoice: create(:invoice, organization:, customer:, invoice_type: :one_off), credit_amount_cents: 30, balance_amount_cents: 30) }

      before { credit_note }

      it "applies the credit note after taxes" do
        result = create_service.call

        expect(result).to be_success
        invoice = result.invoice.reload
        expect(invoice).to have_attributes(
          fees_amount_cents: 100,
          coupons_amount_cents: 0,
          sub_total_excluding_taxes_amount_cents: 100, # 100 fee, no coupon
          taxes_amount_cents: 20, # 20 % of 100 fee
          sub_total_including_taxes_amount_cents: 120, # 100 + 20 tax
          credit_notes_amount_cents: 30, # whole balance of 30
          prepaid_credit_amount_cents: 0,
          total_amount_cents: 90, # 120 - 30 credit note
          payment_status: "pending",
          status: "finalized"
        )
        expect(credit_note.reload.balance_amount_cents).to eq(0) # 30 - 30
      end
    end

    context "with a wallet" do
      let(:wallet) { create(:wallet, :with_inbound_transaction, customer:, balance_cents: 50, credits_balance: 50) }

      before { wallet }

      it "applies the prepaid credits after taxes" do
        result = create_service.call

        expect(result).to be_success
        invoice = result.invoice.reload
        expect(invoice).to have_attributes(
          fees_amount_cents: 100,
          coupons_amount_cents: 0,
          sub_total_excluding_taxes_amount_cents: 100, # 100 fee, no coupon
          taxes_amount_cents: 20, # 20 % of 100 fee
          sub_total_including_taxes_amount_cents: 120, # 100 + 20 tax
          credit_notes_amount_cents: 0,
          prepaid_credit_amount_cents: 50, # whole balance of 50
          total_amount_cents: 70, # 120 - 50 wallet
          payment_status: "pending",
          status: "finalized"
        )
        expect(wallet.reload.balance_cents).to eq(0) # 50 - 50
      end
    end

    context "with a coupon, a credit note and a wallet" do
      let(:applied_coupon) { create(:applied_coupon, customer:, coupon: create(:coupon, organization:), amount_cents: 10, amount_currency: "EUR") }
      let(:wallet) { create(:wallet, :with_inbound_transaction, customer:, balance_cents: 100, credits_balance: 100) }
      let(:credit_note) { create(:credit_note, customer:, invoice: create(:invoice, organization:, customer:, invoice_type: :one_off), credit_amount_cents: 30, balance_amount_cents: 30) }

      before do
        applied_coupon
        wallet
        credit_note
      end

      it "applies the coupon before taxes, then the credit note and the prepaid credits" do
        result = create_service.call

        expect(result).to be_success
        invoice = result.invoice.reload
        expect(invoice).to have_attributes(
          fees_amount_cents: 100,
          coupons_amount_cents: 10, # whole coupon of 10
          sub_total_excluding_taxes_amount_cents: 90, # 100 fee - 10 coupon
          taxes_amount_cents: 18, # 20 % of (100 fee - 10 coupon)
          sub_total_including_taxes_amount_cents: 108, # 90 + 18 tax
          credit_notes_amount_cents: 30, # whole balance of 30
          prepaid_credit_amount_cents: 78, # 108 - 30 credit note
          total_amount_cents: 0, # 108 - 30 credit note - 78 wallet
          payment_status: "succeeded",
          status: "finalized"
        )
        expect(applied_coupon.reload.status).to eq("terminated")
        expect(invoice.credits.coupon_kind.sole.amount_cents).to eq(10)
        expect(credit_note.reload.balance_amount_cents).to eq(0) # 30 - 30
        expect(wallet.reload.balance_cents).to eq(22) # 100 - 78
      end
    end

    context "when an error occurs" do
      context "with a stale object error" do
        it "propagates the error" do
          allow_any_instance_of(Credits::AppliedPrepaidCreditsService) # rubocop:disable RSpec/AnyInstance
            .to receive(:call).and_raise(ActiveRecord::StaleObjectError)

          expect { create_service.call }.to raise_error(ActiveRecord::StaleObjectError)
        end
      end

      context "with a failed to acquire lock error" do
        it "propagates the error" do
          allow_any_instance_of(Credits::AppliedPrepaidCreditsService) # rubocop:disable RSpec/AnyInstance
            .to receive(:call).and_raise(BaseLockService::FailedToAcquireLock)

          expect { create_service.call }.to raise_error(BaseLockService::FailedToAcquireLock)
        end
      end
    end
  end
end
