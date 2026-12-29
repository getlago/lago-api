# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::AdvanceChargesService do
  subject(:invoice_service) do
    billing_contexts = subscriptions.map { |subscription| Billing::Context.from(subscription:) }
    described_class.new(billing_contexts:, billing_at:)
  end

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:tax_rate) { 89 }
  let(:tax) { create(:tax, organization:, rate: tax_rate) }

  describe "#call" do
    let(:subscription) do
      create(
        :subscription,
        plan:,
        customer:,
        subscription_at: started_at.to_date,
        started_at:,
        created_at: started_at
      )
    end
    let(:subscriptions) { [subscription] }

    let(:billable_metric) { create(:billable_metric, organization:, code: "new_user") }
    let(:billing_at) { Time.zone.now.beginning_of_month + 1.hour }
    let(:started_at) { Time.zone.now - 2.years }

    let(:plan) { create(:plan, organization:, interval: "monthly", pay_in_advance: true) }

    let(:reference) { "Charges paid in advance" }

    def fee_boundaries
      prev_month = billing_at - 1.month
      charges_from_datetime = prev_month.beginning_of_month
      charges_to_datetime = prev_month.end_of_month

      {
        timestamp: rand(charges_from_datetime..charges_to_datetime),
        charges_from_datetime:,
        charges_to_datetime:
      }
    end

    before do
      allow(Invoices::Payments::CreateService).to receive(:call_async)
      allow(Invoices::TransitionToFinalStatusService).to receive(:call).and_call_original
    end

    context "when the organization is deactivated" do
      include_context "with self-serve enabled"

      let(:organization) { create(:organization, :deactivated) }

      it "leaves the paid fees without an invoice" do
        charge = create(:standard_charge, :regroup_paid_fees, plan:)
        fee = create(:charge_fee, organization_id: organization.id, payment_status: :succeeded, succeeded_at: billing_at - 1.month,
          invoice_id: nil, subscription:, charge:, properties: fee_boundaries)

        expect { invoice_service.call }.not_to change(Invoice, :count)
        expect(fee.reload.invoice_id).to be_nil

        organization.update!(activation_status: "active", deactivation_reason: nil, deactivated_at: nil)
        contexts = [Billing::Context.from(subscription: Subscription.find(subscription.id))]
        described_class.call!(billing_contexts: contexts, billing_at:)
        expect(fee.reload.invoice).to be_advance_charges
      end
    end

    context "with existing standalone fees" do
      before do
        tax
        charge = create(:standard_charge, :regroup_paid_fees, plan: subscription.plan)
        succeeded_fees = create_list(
          :charge_fee,
          3,
          organization_id: organization.id,
          payment_status: :succeeded,
          succeeded_at: billing_at - 1.month,
          invoice_id: nil,
          subscription:,
          charge:,
          amount_cents: 61,
          taxes_amount_cents: 16,
          properties: fee_boundaries
        )
        create_list(:charge_fee, 2, :failed, invoice_id: nil, subscription:, charge:, amount_cents: 100, properties: fee_boundaries)

        create(
          :charge_fee,
          payment_status: :succeeded,
          succeeded_at: (billing_at - 1.month).end_of_month + 1.day,
          invoice_id: nil,
          subscription:,
          charge:,
          properties: {
            timestamp: (billing_at - 1.month).end_of_month + 1.day # ??
          }
        )

        succeeded_fees.each { |fee| Fees::ApplyTaxesService.call(fee:) }
      end

      it "creates invoices" do
        result = invoice_service.call
        expect(result).to be_success

        expect(result.invoice.fees.count).to eq 3

        expect(result.invoice.total_amount_cents).to eq(61 * 3 + 16 * 3)
        expect(result.invoice.taxes_amount_cents).to eq(16 * 3) # Sum of taxes in each paid fees

        expect(result.invoice).to be_finalized.and(have_attributes({
          invoice_type: "advance_charges",
          currency: "EUR",
          issuing_date: billing_at.to_date,
          skip_charges: false,
          taxes_rate: (16.0 * 100 / 61).round(2)
        }))

        expect(result.invoice.invoice_subscriptions.count).to eq(1)
        sub = result.invoice.invoice_subscriptions.first
        expect(sub.charges_to_datetime).to match_datetime fee_boundaries[:charges_to_datetime]
        expect(sub.charges_from_datetime).to match_datetime fee_boundaries[:charges_from_datetime]
        expect(sub.invoicing_reason).to eq "in_advance_charge_periodic"

        expect(SendWebhookJob).to have_been_enqueued.with("invoice.created", result.invoice)
        expect(Utils::ActivityLog).to have_produced("invoice.created").with(result.invoice)
        expect(Invoices::GenerateDocumentsJob).to have_been_enqueued.with(invoice: result.invoice, notify: false)
        expect(Invoices::TransitionToFinalStatusService).to have_received(:call).with(invoice: result.invoice)

        expect(Payments::ManualCreateJob)
          .to have_been_enqueued.once
          .with(
            organization:,
            params: {
              invoice_id: result.invoice.id,
              amount_cents: result.invoice.total_amount_cents,
              reference:,
              created_at: result.invoice.created_at
            }
          )
      end

      context "with an available credit note for a previously invoiced fee" do
        let(:source_invoice) do
          create(:invoice, organization:, customer:, billing_entity: customer.billing_entity, currency: "EUR", total_amount_cents: 500)
        end
        let(:credit_note) do
          create(
            :credit_note,
            invoice: source_invoice,
            customer:,
            total_amount_cents: 500,
            total_amount_currency: "EUR",
            credit_amount_cents: 500,
            credit_amount_currency: "EUR",
            balance_amount_cents: 500,
            balance_amount_currency: "EUR",
            credit_status: :available
          )
        end

        before { create(:credit_note_item, credit_note:, fee: create(:product_fee, invoice: source_invoice)) }

        it "does not apply the credit to fees already paid in advance" do
          result = invoice_service.call
          invoice = result.invoice.reload

          expect(result).to be_success
          expect(invoice).to have_attributes(total_amount_cents: 231, currency: "EUR")
          expect(invoice.credits.where(credit_note:)).to be_empty
          expect(Credit.where(credit_note:)).to be_empty
          expect(credit_note.reload.balance_amount_cents).to eq(500)
          expect(Payments::ManualCreateJob).to have_been_enqueued.once.with(
            organization:,
            params: {
              invoice_id: invoice.id,
              amount_cents: 231,
              reference:,
              created_at: invoice.created_at
            }
          )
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
              have_attributes(category: "accounting", payment_provider_customer_id: nil, integration_customer_id: xero.id)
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
    end

    context "without any standalone fees" do
      context "without any pay in advance charge" do
        it "does not create an invoice" do
          result = invoice_service.call

          expect(result).to be_success
          expect(result.invoice).to be_nil
        end
      end

      context "when there is a pay in advance charge" do
        before do
          create(:standard_charge, :regroup_paid_fees, plan: subscription.plan)
        end

        it "does not try to create an invoice only to roll back when there are no fees" do
          connection = ActiveRecord::Base.connection
          allow(connection).to receive(:transaction).and_call_original

          result = invoice_service.call
          expect(connection).not_to have_received(:transaction)

          expect(result).to be_success
          expect(result.invoice).to be_nil
        end
      end
    end

    context "when succeeded fees belong to a standalone advance charge" do
      let(:charge) do
        create(:standard_charge, plan:, pay_in_advance: true, invoiceable: false, regroup_paid_fees: nil)
      end
      let(:standalone_fee) do
        create(:charge_fee, :succeeded, organization:, subscription:, charge:, invoice: nil,
          succeeded_at: billing_at - 1.day)
      end

      before do
        standalone_fee
        allow(Invoices::CreateGeneratingService).to receive(:call).and_call_original
      end

      it "does not create and roll back an invoice on each billing run" do
        expect(invoice_service.call.invoice).to be_nil
        expect(invoice_service.call.invoice).to be_nil
        expect(Invoices::CreateGeneratingService).not_to have_received(:call)
        expect(standalone_fee.reload.invoice_id).to be_nil
      end
    end

    context "when there is a successful non invoiceable paid in advance fees" do
      let(:billable_metric) { create(:sum_billable_metric, :recurring, organization:) }
      let(:charge_plan) { plan }
      let(:paid_fee_properties) { fee_boundaries }

      let(:charge) do
        create(
          :charge,
          plan: charge_plan,
          billable_metric:,
          prorated: true,
          pay_in_advance: true,
          invoiceable: false,
          regroup_paid_fees: "invoice",
          properties: {amount: "1"}
        )
      end

      let(:subscription_2) do
        create(:subscription, {
          external_id: subscription.external_id,
          customer: subscription.customer,
          status: :terminated,
          terminated_at: Time.current,
          started_at: Time.current - 1.year,
          plan: charge_plan
        })
      end

      let(:paid_in_advance_fee) do
        create(
          :fee,
          :succeeded,
          organization_id: organization.id,
          succeeded_at: fee_boundaries[:charges_to_datetime] - 2.days,
          invoice_id: nil,
          subscription: subscription_2,
          amount_cents: 999,
          taxes_amount_cents: 24,
          properties: paid_fee_properties,
          charge:
        )
      end

      before { paid_in_advance_fee }

      it "creates invoices" do
        result = invoice_service.call

        expect(result).to be_success
        expect(result.invoice).to be_a Invoice
        expect(result.invoice.fees.count).to eq 1
        expect(result.invoice.total_amount_cents).to eq(999 + 24)
        expect(result.invoice.taxes_amount_cents).to eq 24
        expect(result.invoice.fees_amount_cents).to eq 999

        expect(result.invoice)
          .to be_finalized
          .and have_attributes(
            invoice_type: "advance_charges",
            currency: "EUR",
            issuing_date: billing_at.to_date,
            skip_charges: false
          )

        expect(result.invoice.invoice_subscriptions.count).to eq(1)
        sub = result.invoice.invoice_subscriptions.first
        expect(sub.charges_to_datetime).to match_datetime fee_boundaries[:charges_to_datetime]
        expect(sub.charges_from_datetime).to match_datetime fee_boundaries[:charges_from_datetime]
        expect(sub.invoicing_reason).to eq "in_advance_charge_periodic"
      end

      context "when the terminated predecessor uses a different plan" do
        let(:charge_plan) { create(:plan, organization:, interval: "monthly", pay_in_advance: true) }

        it "invoices the predecessor's regrouped fee even without a regrouping charge on the current plan" do
          invoice = invoice_service.call.invoice

          expect(invoice.fees).to contain_exactly(paid_in_advance_fee)
          expect(paid_in_advance_fee.reload.invoice).to eq(invoice)
        end
      end

      context "when the current subscription has a fee with a future charge boundary" do
        let(:future_fee) do
          create(:fee, :succeeded, organization:, subscription:, charge:, invoice: nil,
            succeeded_at: billing_at - 1.day,
            properties: fee_boundaries.merge(charges_to_datetime: billing_at + 1.day))
        end

        before { future_fee }

        it "uses the original active context to exclude the fee despite a terminated predecessor" do
          expect(invoice_service.call.invoice.fees).to contain_exactly(paid_in_advance_fee)
          expect(future_fee.reload.invoice_id).to be_nil
        end
      end

      context "when a terminated context starts billing an active successor" do
        let(:subscription) do
          create(:subscription, plan:, customer:, status: :terminated, terminated_at: billing_at - 1.day,
            started_at:, subscription_at: started_at.to_date)
        end
        let(:subscription_2) do
          create(:subscription, external_id: subscription.external_id, customer:, plan: charge_plan,
            started_at:, subscription_at: started_at.to_date)
        end
        let(:paid_fee_properties) { fee_boundaries.merge(charges_to_datetime: billing_at + 1.day) }

        it "uses the original terminated context to attach the selected successor's fee" do
          invoice = invoice_service.call.invoice

          expect(invoice.fees).to contain_exactly(paid_in_advance_fee)
        end
      end

      context "when a terminated subscription started after a backdated active subscription" do
        let(:billing_at) { Time.zone.parse("2025-02-01T00:00:00") }
        let(:started_at) { Time.zone.parse("2024-03-01T10:00:00") }

        let(:subscription_2) do
          create(
            :subscription,
            external_id: subscription.external_id,
            customer:,
            status: :terminated,
            terminated_at: Time.zone.parse("2024-04-05T10:00:00"),
            subscription_at: Date.new(2024, 3, 15),
            started_at: Time.zone.parse("2024-03-15T10:00:00"),
            plan:
          )
        end

        it "stamps the invoice subscription with the current billing period" do
          invoice_subscription = invoice_service.call.invoice.invoice_subscriptions.sole

          expect(invoice_subscription).to have_attributes(
            subscription: subscription_2,
            charges_from_datetime: match_datetime("2025-01-01T00:00:00Z"),
            charges_to_datetime: match_datetime("2025-01-31T23:59:59Z")
          )
        end
      end
    end

    context "when re-expanded subscriptions carry different purchase order numbers" do
      let(:billable_metric) { create(:sum_billable_metric, :recurring, organization:) }

      let(:charge) do
        create(
          :charge,
          plan:,
          billable_metric:,
          prorated: true,
          pay_in_advance: true,
          invoiceable: false,
          regroup_paid_fees: "invoice",
          properties: {amount: "1"}
        )
      end

      let(:subscription) do
        create(
          :subscription,
          plan:,
          customer:,
          subscription_at: started_at.to_date,
          started_at:,
          created_at: started_at,
          purchase_order_number: "PO-1"
        )
      end

      # Same external_id as `subscription` (an upgrade rotation), so the re-expansion
      # by external_id pulls it in alongside `subscription` despite a different PO.
      let(:subscription_2) do
        create(
          :subscription,
          external_id: subscription.external_id,
          customer:,
          status: :terminated,
          terminated_at: Time.current,
          started_at: Time.current - 1.year,
          plan:,
          purchase_order_number: "PO-2"
        )
      end

      before do
        create(:fee, :succeeded, organization_id: organization.id, succeeded_at: fee_boundaries[:charges_to_datetime] - 2.days, invoice_id: nil, subscription:, amount_cents: 100, taxes_amount_cents: 0, properties: fee_boundaries, charge:)
        create(:fee, :succeeded, organization_id: organization.id, succeeded_at: fee_boundaries[:charges_to_datetime] - 2.days, invoice_id: nil, subscription: subscription_2, amount_cents: 200, taxes_amount_cents: 0, properties: fee_boundaries, charge:)
      end

      it "creates a separate advance-charges invoice per purchase order number" do
        expect { invoice_service.call }
          .to change { Invoice.where(invoice_type: :advance_charges).count }.by(2)

        invoices = Invoice.where(invoice_type: :advance_charges)
        expect(invoices.map(&:purchase_order_number)).to match_array(%w[PO-1 PO-2])
        expect(invoices.find_by!(purchase_order_number: "PO-1").fees.pluck(:subscription_id)).to eq([subscription.id])
        expect(invoices.find_by!(purchase_order_number: "PO-2").fees.pluck(:subscription_id)).to eq([subscription_2.id])
      end

      context "when the subscriptions carry different payment terms instead" do
        before do
          subscription.update!(purchase_order_number: nil, payment_term: {"term_type" => "net", "days" => 30})
          subscription_2.update!(purchase_order_number: nil, payment_term: {"term_type" => "end_of_month"})
        end

        it "creates a separate advance-charges invoice per payment term" do
          expect { invoice_service.call }
            .to change { Invoice.where(invoice_type: :advance_charges).count }.by(2)
        end
      end

      context "when the subscriptions carry the same payment term instead" do
        before do
          subscription.update!(purchase_order_number: nil, payment_term: {"term_type" => "net", "days" => 30})
          subscription_2.update!(purchase_order_number: nil, payment_term: {"term_type" => "net", "days" => 30})
        end

        it "creates a single advance-charges invoice with that payment term" do
          expect { invoice_service.call }
            .to change { Invoice.where(invoice_type: :advance_charges).count }.by(1)

          invoice = Invoice.find_by!(invoice_type: :advance_charges)
          expect(invoice.payment_term).to eq({"term_type" => "net", "days" => 30})
          expect(invoice.payment_term_source).to eq("subscription")
          expect(invoice.fees.pluck(:subscription_id)).to match_array([subscription.id, subscription_2.id])
        end

        context "when the customer has another payment term" do
          before { customer.update!(payment_term: {"term_type" => "end_of_month"}) }

          it "snapshots the subscriptions' term instead of the customer's" do
            invoice_service.call

            invoice = Invoice.find_by!(invoice_type: :advance_charges)
            expect(invoice.payment_term).to eq({"term_type" => "net", "days" => 30})
            expect(invoice.payment_term_source).to eq("subscription")
          end
        end
      end
    end

    context "when re-expanded subscriptions belong to different billing entities" do
      let(:billable_metric) { create(:sum_billable_metric, :recurring, organization:) }
      let(:other_billing_entity) { create(:billing_entity, organization:) }

      let(:charge) do
        create(
          :charge,
          plan:,
          billable_metric:,
          prorated: true,
          pay_in_advance: true,
          invoiceable: false,
          regroup_paid_fees: "invoice",
          properties: {amount: "1"}
        )
      end

      let(:subscription) do
        create(
          :subscription,
          plan:,
          customer:,
          subscription_at: started_at.to_date,
          started_at:,
          created_at: started_at
        )
      end

      # Same external_id as `subscription` (an upgrade rotation), so the re-expansion
      # by external_id pulls it in alongside `subscription` despite a different entity.
      let(:subscription_2) do
        create(
          :subscription,
          external_id: subscription.external_id,
          customer:,
          status: :terminated,
          terminated_at: Time.current,
          started_at: Time.current - 1.year,
          plan:,
          billing_entity: other_billing_entity
        )
      end

      before do
        create(:fee, :succeeded, organization_id: organization.id, succeeded_at: fee_boundaries[:charges_to_datetime] - 2.days, invoice_id: nil, subscription:, amount_cents: 100, taxes_amount_cents: 0, properties: fee_boundaries, charge:)
        create(:fee, :succeeded, organization_id: organization.id, succeeded_at: fee_boundaries[:charges_to_datetime] - 2.days, invoice_id: nil, subscription: subscription_2, amount_cents: 200, taxes_amount_cents: 0, properties: fee_boundaries, charge:)
      end

      it "creates a separate advance-charges invoice per billing entity" do
        expect { invoice_service.call }
          .to change { Invoice.where(invoice_type: :advance_charges).count }.by(2)

        invoices = Invoice.where(invoice_type: :advance_charges)
        expect(invoices.map(&:billing_entity)).to match_array([customer.billing_entity, other_billing_entity])
      end

      context "when only the billing entities have a payment term" do
        before do
          customer.billing_entity.update!(payment_term: {"term_type" => "net", "days" => 30})
          other_billing_entity.update!(payment_term: {"term_type" => "end_of_month"})
        end

        it "snapshots the term of the billing entity issuing each invoice" do
          invoice_service.call

          invoices = Invoice.where(invoice_type: :advance_charges)
          expect(invoices.find_by!(billing_entity: customer.billing_entity)).to have_attributes(
            payment_term: {"term_type" => "net", "days" => 30},
            payment_term_source: "billing_entity"
          )
          expect(invoices.find_by!(billing_entity: other_billing_entity)).to have_attributes(
            payment_term: {"term_type" => "end_of_month"},
            payment_term_source: "billing_entity"
          )
        end
      end
    end

    context "when re-expanded subscriptions are invoiced apart by periodic billing" do
      let(:billable_metric) { create(:sum_billable_metric, :recurring, organization:) }

      let(:charge) do
        create(:charge, plan:, billable_metric:, prorated: true, pay_in_advance: true, invoiceable: false, regroup_paid_fees: "invoice", properties: {amount: "1"})
      end

      # Same external_id as `subscription` (an upgrade rotation), so the re-expansion
      # by external_id pulls it in alongside `subscription`.
      let(:subscription_2) do
        create(
          :subscription,
          external_id: subscription.external_id,
          customer:,
          status: :terminated,
          terminated_at: Time.current,
          started_at: Time.current - 1.year,
          plan:,
          **subscription_2_attributes
        )
      end

      before do
        create(:fee, :succeeded, organization_id: organization.id, succeeded_at: fee_boundaries[:charges_to_datetime] - 2.days, invoice_id: nil, subscription:, amount_cents: 100, taxes_amount_cents: 0, properties: fee_boundaries, charge:)
        create(:fee, :succeeded, organization_id: organization.id, succeeded_at: fee_boundaries[:charges_to_datetime] - 2.days, invoice_id: nil, subscription: subscription_2, amount_cents: 200, taxes_amount_cents: 0, properties: fee_boundaries, charge:)
      end

      shared_examples "an advance-charges invoice per subscription" do
        it "creates a separate advance-charges invoice for each subscription" do
          expect { invoice_service.call }
            .to change { Invoice.where(invoice_type: :advance_charges).count }.by(2)

          invoices = Invoice.where(invoice_type: :advance_charges)
          expect(invoices.map { |invoice| invoice.fees.map(&:subscription_id) })
            .to match_array([[subscription.id], [subscription_2.id]])
        end
      end

      context "when they use different payment methods" do
        let(:subscription_2_attributes) { {payment_method_type: "manual"} }

        it_behaves_like "an advance-charges invoice per subscription"
      end

      context "when one of them opted out of invoice consolidation" do
        let(:subscription_2_attributes) { {consolidate_invoice: false} }

        it_behaves_like "an advance-charges invoice per subscription"
      end
    end

    context "when re-expanded subscriptions are billed in different currencies" do
      let(:billable_metric) { create(:sum_billable_metric, :recurring, organization:) }
      let(:plan) { create(:plan, organization:, interval: "monthly", pay_in_advance: true, amount_currency: "EUR") }
      let(:usd_plan) { create(:plan, organization:, interval: "monthly", pay_in_advance: true, amount_currency: "USD") }

      let(:charge) do
        create(:charge, plan:, billable_metric:, prorated: true, pay_in_advance: true, invoiceable: false, regroup_paid_fees: "invoice", properties: {amount: "1"})
      end
      let(:usd_charge) do
        create(:charge, plan: usd_plan, billable_metric:, prorated: true, pay_in_advance: true, invoiceable: false, regroup_paid_fees: "invoice", properties: {amount: "1"})
      end

      # Same external_id as `subscription` (an upgrade to a plan in another currency), so the
      # re-expansion by external_id pulls it in alongside `subscription` despite the other currency.
      let(:subscription_2) do
        create(
          :subscription,
          external_id: subscription.external_id,
          customer:,
          status: :terminated,
          terminated_at: Time.current,
          started_at: Time.current - 1.year,
          plan: usd_plan
        )
      end

      before do
        create(:fee, :succeeded, organization_id: organization.id, succeeded_at: fee_boundaries[:charges_to_datetime] - 2.days, invoice_id: nil, subscription:, amount_cents: 100, amount_currency: "EUR", taxes_amount_cents: 0, properties: fee_boundaries, charge:)
        create(:fee, :succeeded, organization_id: organization.id, succeeded_at: fee_boundaries[:charges_to_datetime] - 2.days, invoice_id: nil, subscription: subscription_2, amount_cents: 200, amount_currency: "USD", taxes_amount_cents: 0, properties: fee_boundaries, charge: usd_charge)
      end

      it "creates a separate advance-charges invoice per currency" do
        expect { invoice_service.call }
          .to change { Invoice.where(invoice_type: :advance_charges).count }.by(2)

        invoices = Invoice.where(invoice_type: :advance_charges).index_by(&:currency)
        expect(invoices.keys).to match_array(%w[EUR USD])
        expect(invoices["EUR"].fees.map(&:subscription_id)).to eq([subscription.id])
        expect(invoices["EUR"].fees_amount_cents).to eq(100)
        expect(invoices["USD"].fees.map(&:subscription_id)).to eq([subscription_2.id])
        expect(invoices["USD"].fees_amount_cents).to eq(200)
      end
    end

    context "when re-expanded subscriptions share the same purchase order number" do
      let(:billable_metric) { create(:sum_billable_metric, :recurring, organization:) }

      let(:charge) do
        create(
          :charge,
          plan:,
          billable_metric:,
          prorated: true,
          pay_in_advance: true,
          invoiceable: false,
          regroup_paid_fees: "invoice",
          properties: {amount: "1"}
        )
      end

      let(:subscription) do
        create(
          :subscription,
          plan:,
          customer:,
          subscription_at: started_at.to_date,
          started_at:,
          created_at: started_at,
          purchase_order_number: "PO-1"
        )
      end

      # Same external_id as `subscription` (an upgrade rotation), so the re-expansion
      # by external_id pulls it in alongside `subscription`, sharing the same PO.
      let(:subscription_2) do
        create(
          :subscription,
          external_id: subscription.external_id,
          customer:,
          status: :terminated,
          terminated_at: Time.current,
          started_at: Time.current - 1.year,
          plan:,
          purchase_order_number: "PO-1"
        )
      end

      before do
        create(:fee, :succeeded, organization_id: organization.id, succeeded_at: fee_boundaries[:charges_to_datetime] - 2.days, invoice_id: nil, subscription:, amount_cents: 100, taxes_amount_cents: 0, properties: fee_boundaries, charge:)
        create(:fee, :succeeded, organization_id: organization.id, succeeded_at: fee_boundaries[:charges_to_datetime] - 2.days, invoice_id: nil, subscription: subscription_2, amount_cents: 200, taxes_amount_cents: 0, properties: fee_boundaries, charge:)
      end

      it "consolidates both subscriptions onto one invoice stamped with the shared PO" do
        expect { invoice_service.call }
          .to change { Invoice.where(invoice_type: :advance_charges).count }.by(1)

        invoice = Invoice.where(invoice_type: :advance_charges).sole
        expect(invoice.purchase_order_number).to eq("PO-1")
        expect(invoice.invoice_subscriptions.count).to eq(2)
      end
    end

    context "when re-expanded subscriptions have no purchase order number" do
      let(:billable_metric) { create(:sum_billable_metric, :recurring, organization:) }

      let(:charge) do
        create(
          :charge,
          plan:,
          billable_metric:,
          prorated: true,
          pay_in_advance: true,
          invoiceable: false,
          regroup_paid_fees: "invoice",
          properties: {amount: "1"}
        )
      end

      # Same external_id as `subscription` (an upgrade rotation); neither carries a PO.
      let(:subscription_2) do
        create(
          :subscription,
          external_id: subscription.external_id,
          customer:,
          status: :terminated,
          terminated_at: Time.current,
          started_at: Time.current - 1.year,
          plan:
        )
      end

      before do
        create(:fee, :succeeded, organization_id: organization.id, succeeded_at: fee_boundaries[:charges_to_datetime] - 2.days, invoice_id: nil, subscription:, amount_cents: 100, taxes_amount_cents: 0, properties: fee_boundaries, charge:)
        create(:fee, :succeeded, organization_id: organization.id, succeeded_at: fee_boundaries[:charges_to_datetime] - 2.days, invoice_id: nil, subscription: subscription_2, amount_cents: 200, taxes_amount_cents: 0, properties: fee_boundaries, charge:)
      end

      it "consolidates both subscriptions onto one invoice with no PO" do
        expect { invoice_service.call }
          .to change { Invoice.where(invoice_type: :advance_charges).count }.by(1)

        invoice = Invoice.where(invoice_type: :advance_charges).sole
        expect(invoice.purchase_order_number).to be_nil
        expect(invoice.invoice_subscriptions.count).to eq(2)
      end
    end

    context "with integration requiring sync" do
      before do
        tax
        charge = create(:standard_charge, :regroup_paid_fees, plan: subscription.plan)
        create(
          :charge_fee,
          organization_id: organization.id,
          payment_status: :succeeded,
          succeeded_at: billing_at - 1.month,
          invoice_id: nil,
          subscription:,
          charge:,
          amount_cents: 100,
          properties: fee_boundaries
        )

        allow_any_instance_of(Invoice).to receive(:should_sync_invoice?).and_return(true) # rubocop:disable RSpec/AnyInstance
      end

      it "creates invoices" do
        result = invoice_service.call

        expect(Integrations::Aggregator::Invoices::CreateJob).to have_been_enqueued.with(invoice: result.invoice)
      end
    end
  end
end
