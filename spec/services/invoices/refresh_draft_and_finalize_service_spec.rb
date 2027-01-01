# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::RefreshDraftAndFinalizeService do
  subject(:finalize_service) { described_class.new(invoice:) }

  describe "#call" do
    let(:organization) { create(:organization) }
    let(:billing_entity) { create(:billing_entity, organization:) }
    let(:customer) { create(:customer, organization:, billing_entity:) }

    let(:invoice) do
      create(
        :invoice,
        :draft,
        :with_subscriptions,
        organization:,
        customer:,
        subscriptions: [subscription],
        currency: "EUR",
        issuing_date: Time.zone.at(timestamp).to_date
      )
    end

    let(:subscription) do
      create(
        :subscription,
        customer:,
        plan:,
        subscription_at: started_at,
        started_at:,
        created_at: started_at
      )
    end

    let(:timestamp) { Time.zone.now - 1.year }
    let(:started_at) { Time.zone.now - 2.years }
    let(:fee) { create(:fee, invoice:, subscription:) }
    let(:plan) { create(:plan, organization:, interval: "monthly") }
    let(:credit_note) { create(:credit_note, :draft, invoice:) }
    let(:billable_metric) { create(:billable_metric, organization:, aggregation_type: "count_agg") }

    let(:standard_charge) do
      create(:standard_charge, plan: subscription.plan, charge_model: "standard", billable_metric:)
    end

    let(:event) do
      create(
        :event,
        organization:,
        subscription: subscription,
        code: billable_metric.code,
        timestamp: Time.current.beginning_of_month - 2.days
      )
    end

    before do
      standard_charge
      event

      allow(Invoices::Payments::CreateService).to receive(:call_async).and_call_original
      allow(Invoices::TransitionToFinalStatusService).to receive(:call).and_call_original
    end

    [
      :one_off,
      :add_on,
      :credit,
      :advance_charges,
      :progressive_billing
    ].each do |invoice_type|
      context "when invoice is #{invoice_type}" do
        let(:invoice) { create(:invoice, :draft, organization:, customer:, invoice_type:) }

        it "returns a forbidden failure" do
          result = finalize_service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ForbiddenFailure)
        end
      end
    end

    it "marks the invoice as finalized" do
      expect { finalize_service.call }
        .to change(invoice, :status).from("draft").to("finalized")
      expect(Invoices::TransitionToFinalStatusService).to have_received(:call).with(invoice:)
    end

    it "enqueues no contract snapshot cleanup for a subscription invoice" do
      described_class.call(invoice:)

      expect(RecurringAggregationSnapshots::DeleteInvoiceTerminatedContractsJob).not_to have_been_enqueued
    end

    context "with a non-recurring invoice" do
      let(:billing_entity) { create(:billing_entity, organization:, subscription_invoice_issuing_date_adjustment: "keep_anchor") }

      it "updates the issuing date" do
        invoice.customer.update(timezone: "America/New_York")

        freeze_time do
          current_date = Time.current.in_time_zone("America/New_York").to_date

          expect { finalize_service.call }
            .to change { invoice.reload.issuing_date }.to(current_date)
            .and change { invoice.reload.payment_due_date }.to(current_date)
        end
      end
    end

    context "when the refresh of a subscription invoice crosses local midnight" do
      let(:customer) { create(:customer, organization:, billing_entity:, timezone: "America/New_York") }

      # 23:59:59 on February 2 in New York (UTC-5)
      around { |example| travel_to(Time.utc(2026, 2, 3, 4, 59, 59)) { example.run } }

      before do
        invoice.update!(payment_term: {term_type: "net", days: 10}, net_payment_term: 10)
        allow(Invoices::RefreshDraftService).to receive(:call).and_wrap_original do |original, **kwargs|
          travel 2.seconds
          original.call(**kwargs)
        end
      end

      it "keeps the day the finalization started and computes the due date from it" do
        described_class.call!(invoice:)

        expect(invoice.reload).to have_attributes(
          status: "finalized",
          finalized_at: Time.utc(2026, 2, 3, 5, 0, 1), # February 3 in New York
          issuing_date: Date.new(2026, 2, 2),
          payment_due_date: Date.new(2026, 2, 12) # Feb 2 + net 10 days
        )
      end
    end

    context "with a billing operation invoice" do
      let(:contract_entity) { create(:billing_entity, organization:, subscription_invoice_issuing_date_adjustment: "keep_anchor") }
      let(:reason) { :contract_activation }
      let(:billing_at) { Time.utc(2026, 2, 1, 5) }
      let(:invoice) do
        create(:invoice, :draft, organization:, customer:, invoice_type: :contract, billing_entity: contract_entity,
          currency: "EUR", timezone: "America/New_York", created_at: Time.utc(2026, 2, 2, 2), issuing_date: Date.new(2026, 2, 4))
      end
      let(:contract) { create(:contract, organization:, customer:, billing_entity: contract_entity, started_at: Time.utc(2026, 1, 1, 5)) }
      let(:product) { create(:product, :fixed, organization:) }
      let(:rate_card) { create(:rate_card, organization:, product:, currency: "EUR", billing_timing: "arrears") }
      let(:contract_rate_card) do
        create(:contract_rate_card, organization:, contract:, rate_card:,
          effective_date: Date.new(2026, 1, 1), billing_anchor_date: Date.new(2026, 1, 1), units: 1)
      end

      before do
        create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2025, 1, 1),
          billing_interval_count: 1, billing_interval_unit: "month", rate_properties: {"amount" => "10.00"})
        create(:billing_operation, organization:, customer:, contract_rate_card:, invoice:,
          action_type: "close_fixed_arrears", reason:, billing_at:,
          target_cycle_started_at: Time.utc(2026, 1, 1, 5))
        customer.update!(timezone: "America/New_York")
      end

      it "issues an activation invoice on the customer's finalization day" do
        travel_to(Time.utc(2026, 2, 3, 2)) { described_class.call!(invoice:) }

        expect(invoice.reload).to have_attributes(
          status: "finalized", issuing_date: Date.new(2026, 2, 2), payment_due_date: Date.new(2026, 2, 2)
        )
      end

      context "when the draft refresh crosses local midnight" do
        before do
          allow(Invoices::RefreshDraftService).to receive(:call).and_wrap_original do |original, **kwargs|
            travel 2.seconds
            original.call(**kwargs)
          end
        end

        it "uses the day the invoice is finalized" do
          travel_to(Time.utc(2026, 2, 3, 4, 59, 59))
          described_class.call!(invoice:)

          expect(invoice.reload).to have_attributes(
            finalized_at: Time.utc(2026, 2, 3, 5, 0, 1),
            issuing_date: Date.new(2026, 2, 3), payment_due_date: Date.new(2026, 2, 3)
          )
        end
      end

      context "with a periodic continuation" do
        let(:reason) { :periodic_continuation }

        it "uses the renewal anchor even if the draft still has the old grace projection" do
          queries = travel_to(Time.utc(2026, 2, 3, 2)) { capture_sql { described_class.call!(invoice:) } }

          expect(queries.grep(/FROM "billing_operations"/).size).to eq(1)
          expect(invoice.reload).to have_attributes(
            status: "finalized", issuing_date: Date.new(2026, 2, 1), payment_due_date: Date.new(2026, 2, 1)
          )
        end

        context "when catching up a previous billing day" do
          let(:billing_at) { Time.utc(2026, 2, 1, 4) }

          it "uses the finalization date instead of the anchor" do
            travel_to(Time.utc(2026, 2, 3, 2)) { described_class.call!(invoice:) }

            expect(invoice.reload).to have_attributes(status: "finalized", issuing_date: Date.new(2026, 2, 2))
          end
        end
      end

      context "when the contract is terminated and the operation processed" do
        let(:contract) do
          create(:contract, :terminated, organization:, customer:, started_at: Time.utc(2026, 1, 1, 5), terminated_at: Time.utc(2026, 2, 1, 5))
        end
        let(:other_contract) { create(:contract, :terminated, organization:, customer:) }
        let(:metered_product) { create(:product, organization:) }

        before do
          contract_rate_card.update!(next_billing_at: nil)
          invoice.billing_operations.sole.update!(processed_at: Time.utc(2026, 2, 1, 5))
          create(:contract_recurring_aggregation_snapshot, organization:, contract:, product: metered_product)
          create(:contract_recurring_aggregation_snapshot, organization:, contract: other_contract, product: metered_product)
        end

        it "deletes the recurring snapshots of the contract only" do
          perform_enqueued_jobs(only: RecurringAggregationSnapshots::DeleteInvoiceTerminatedContractsJob) { described_class.call!(invoice:) }

          expect(ContractRecurringAggregationSnapshot.pluck(:contract_id)).to eq([other_contract.id])
        end

        context "when the cleanup fails" do
          before do
            allow(RecurringAggregationSnapshots::DeleteInvoiceTerminatedContractsService).to receive(:call!).and_raise(ActiveRecord::LockWaitTimeout)
          end

          it "finalizes the invoice and leaves the cleanup to a job enqueued after the commit" do
            expect { described_class.call(invoice:) }
              .to have_enqueued_job_after_commit(RecurringAggregationSnapshots::DeleteInvoiceTerminatedContractsJob).with(invoice)
            expect(invoice.reload).to be_finalized
            expect(SendWebhookJob).to have_been_enqueued.with("invoice.created", invoice)
          end
        end

        context "with another draft of the contract" do
          before do
            create(:billing_operation, organization:, customer:, contract_rate_card:,
              invoice: create(:invoice, :draft, organization:, customer:, invoice_type: :contract),
              action_type: "close_fixed_arrears", billing_at: Time.utc(2026, 1, 15, 5),
              target_cycle_started_at: Time.utc(2026, 1, 1, 5), processed_at: Time.utc(2026, 1, 15, 5))
          end

          it "keeps them for that draft" do
            perform_enqueued_jobs(only: RecurringAggregationSnapshots::DeleteInvoiceTerminatedContractsJob) { described_class.call!(invoice:) }

            expect(ContractRecurringAggregationSnapshot.where(contract:).count).to eq(1)
          end
        end
      end
    end

    context "with a snapshotted payment term" do
      before do
        invoice.update!(payment_term: {term_type: "net", days: 10}, net_payment_term: 10)
      end

      it "computes the due date from the snapshot, ignoring a later customer term change" do
        invoice.customer.update!(payment_term: {term_type: "net", days: 3}, net_payment_term: 3)

        freeze_time do
          expect { finalize_service.call }
            .to change { invoice.reload.payment_due_date }.to(Time.current.to_date + 10.days)
        end
      end
    end

    context "with a pre-feature draft (no jsonb snapshot)" do
      before do
        invoice.update!(payment_term: nil, net_payment_term: 10)
      end

      it "derives the due date from the invoice's integer alias" do
        freeze_time do
          expect { finalize_service.call }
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
          expect { finalize_service.call }.not_to change { invoice.reload.issuing_date }
        end
      end

      context "with issuing date adjustment set to align_with_finalization_date" do
        let(:subscription_invoice_issuing_date_adjustment) { "align_with_finalization_date" }

        it "updates the issuing date" do
          freeze_time do
            current_date = Time.current.in_time_zone("America/New_York").to_date

            expect { finalize_service.call }
              .to change { invoice.reload.issuing_date }.to(current_date)
              .and change { invoice.reload.payment_due_date }.to(current_date)
          end
        end
      end
    end

    it "generates expected fees" do
      result = finalize_service.call

      expect(result).to be_success
      expect(result.invoice.fees.charge.count).to eq(1)
      expect(result.invoice.fees.subscription.count).to eq(1)
    end

    context "when the subscription purchase order number changed before finalization" do
      let(:invoice) do
        create(
          :invoice,
          :draft,
          :with_subscriptions,
          organization:,
          customer:,
          subscriptions: [subscription],
          currency: "EUR",
          issuing_date: Time.zone.at(timestamp).to_date,
          purchase_order_number: "PO-ORIGINAL"
        )
      end

      let(:subscription) do
        create(
          :subscription,
          customer:,
          plan:,
          subscription_at: started_at,
          started_at:,
          created_at: started_at,
          purchase_order_number: "PO-UPDATED"
        )
      end

      it "keeps the draft invoice purchase order number" do
        result = finalize_service.call

        expect(result).to be_success
        expect(result.invoice).to be_finalized
        expect(result.invoice.purchase_order_number).to eq("PO-ORIGINAL")
      end
    end

    it_behaves_like "syncs invoice" do
      let(:service_call) { finalize_service.call }
    end

    it_behaves_like "publishes a finalized invoice", webhook: "invoice.created", after_commit: true, log_after_commit: false, order: :payment_last, before_commit: [] do
      let(:publish_call) { finalize_service.call }
    end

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

    it_behaves_like "applies invoice_custom_sections" do
      let(:service_call) { finalize_service.call }
    end

    it "enqueues GenerateDocumentsJob with email false" do
      expect do
        finalize_service.call
      end.to have_enqueued_job(Invoices::GenerateDocumentsJob).with(hash_including(notify: false))
    end

    it "flags lifetime usage for refresh" do
      create(:usage_threshold, plan:)

      finalize_service.call

      expect(subscription.reload.lifetime_usage.recalculate_invoiced_usage).to be(true)
    end

    context "with lago_premium", :premium do
      it "enqueues GenerateDocumentsJob with email true" do
        expect do
          finalize_service.call
        end.to have_enqueued_job(Invoices::GenerateDocumentsJob).with(hash_including(notify: true))
      end

      context "when organization does not have right email settings" do
        before { invoice.billing_entity.update!(email_settings: []) }

        it "enqueues GenerateDocumentsJob with email false" do
          expect do
            finalize_service.call
          end.to have_enqueued_job(Invoices::GenerateDocumentsJob).with(hash_including(notify: false))
        end
      end
    end

    it "creates a payment" do
      allow(Invoices::Payments::CreateService).to receive(:call_async)

      finalize_service.call
      expect(Invoices::Payments::CreateService).to have_received(:call_async)
    end

    context "when the refreshed invoice is worth zero and the customer skips zero amount invoices" do
      let(:customer) { create(:customer, organization:, billing_entity:, finalize_zero_amount_invoice: "skip") }
      let(:plan) { create(:plan, organization:, interval: "monthly", amount_cents: 0) }
      let(:standard_charge) { create(:standard_charge, plan:, billable_metric:, properties: {amount: "0"}) }

      it "closes the invoice, enqueues no webhook and no documents job, sends no activity log, and requests no payment" do
        result = finalize_service.call

        expect(result.invoice).to be_closed
        expect(result.invoice.fees_amount_cents).to eq(0)
        expect(SendWebhookJob).not_to have_been_enqueued
        expect(Utils::ActivityLog).not_to have_produced("invoice.created").with(result.invoice)
        expect(Invoices::GenerateDocumentsJob).not_to have_been_enqueued
        expect(Invoices::Payments::CreateService).not_to have_received(:call_async)
      end
    end

    context "when invoice does not exist" do
      it "returns an error" do
        result = described_class.call(invoice: nil)
        expect(result).not_to be_success
        expect(result.error.error_code).to eq("invoice_not_found")
      end
    end

    context "when fees already exist" do
      it "regenerates them" do
        create(:fee, invoice:)
        result = finalize_service.call

        expect(result).to be_success
        expect(result.invoice.fees.charge.count).to eq(1)
        expect(result.invoice.fees.subscription.count).to eq(1)
      end
    end

    context "with credit notes" do
      before do
        create(:credit_note_item, credit_note:, fee:)
      end

      it "marks the credit notes as finalized" do
        expect { finalize_service.call }
          .to change { credit_note.reload.status }.from("draft").to("finalized")
      end

      it "calls SegmentTrackJob" do
        invoice = finalize_service.call.invoice
        credit_note = invoice.credit_notes.first

        expect(SegmentTrackJob).to have_been_enqueued.with(
          membership_id: CurrentContext.membership,
          event: "credit_note_issued",
          properties: {
            organization_id: credit_note.organization.id,
            credit_note_id: credit_note.id,
            invoice_id: credit_note.invoice_id,
            credit_note_method: "credit"
          }
        )
      end

      it "enqueues a SendWebhookJob" do
        expect do
          finalize_service.call
        end.to have_enqueued_job(SendWebhookJob).with("credit_note.created", CreditNote)
      end

      it "produces an activity log" do
        result = finalize_service.call

        expect(Utils::ActivityLog).to have_produced("credit_note.created").with(result.invoice.credit_notes.first)
      end

      it "enqueues CreditNotes::GenerateDocumentsJob" do
        expect do
          finalize_service.call
        end.to have_enqueued_job(CreditNotes::GenerateDocumentsJob)
      end
    end

    context "when tax integration is set up" do
      let(:integration) { create(:anrok_integration, organization:) }
      let(:integration_customer) { create(:anrok_customer, integration:, customer:) }

      before do
        integration_customer
        invoice.update(issuing_date: Time.current + 3.months)

        allow(Invoices::ApplyProviderTaxesService).to receive(:call).and_call_original
        allow(Invoices::Payments::CreateService).to receive(:new).and_call_original
      end

      context "when taxes are unknown" do
        it "returns pending invoice" do
          result = finalize_service.call
          expect(invoice.reload.status).to eql("pending")
          expect(result.success?).to be(true)
        end

        it "moves invoice to pending tax state" do
          expect { finalize_service.call }.to change(invoice.reload, :tax_status).from(nil).to("pending")
        end

        it "updates fees despite error result" do
          expect { finalize_service.call }.to change(invoice.fees.charge, :count).from(0).to(1)
            .and change(invoice.fees.subscription, :count).from(0).to(1)
        end

        it "does not send any updates" do
          finalize_service.call
          expect(SendWebhookJob).not_to have_been_enqueued.with("invoice.created", invoice)
          expect(Invoices::GenerateDocumentsJob).not_to have_been_enqueued
          expect(Integrations::Aggregator::Invoices::CreateJob).not_to have_been_enqueued
          expect(Invoices::Payments::CreateService).not_to have_received(:new)
        end

        it "does not change issuing_date on the invoice" do
          expect { finalize_service.call }.not_to change(invoice, :issuing_date)
        end
      end
    end

    context "when sending an invoice that is not draft" do
      let(:invoice) do
        create(
          :invoice,
          :failed,
          :with_subscriptions,
          customer:,
          subscriptions: [subscription],
          currency: "EUR",
          issuing_date: Time.zone.at(timestamp).to_date
        )
      end

      it "does not update the invoice" do
        expect { finalize_service.call }.not_to change { invoice.reload.status }
      end
    end

    context "when invoice is a draft awaiting taxes" do
      let(:invoice) do
        create(
          :invoice,
          :draft,
          :with_subscriptions,
          organization:,
          customer:,
          subscriptions: [subscription],
          currency: "EUR",
          tax_status: :pending,
          issuing_date: Time.zone.at(timestamp).to_date
        )
      end

      it "returns a forbidden failure with cannot_finalize_with_pending_taxes code" do
        result = finalize_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("cannot_finalize_with_pending_taxes")
      end

      it "does not change the invoice status" do
        expect { finalize_service.call }.not_to change { invoice.reload.status }
      end
    end

    context "when invoice has invoice_generation_errors" do
      let(:backtrace) do
        [
          "/app/app/models/invoice.rb:432:in 'generate_organization_sequential_id'",
          "/app/app/models/invoice.rb:395:in..."
        ]
      end

      before do
        ErrorDetail.create(
          owner: invoice,
          organization: invoice.organization,
          error_code: :invoice_generation_error,
          details: {
            backtrace:,
            error: "\"#\\u003cSequenced::SequenceError: Unable to acquire lock on the database\\u003e\"",
            invoice: invoice.to_json(except: [:file, :xml_file]),
            subscriptions: invoice.subscriptions.to_json
          }
        )
      end

      context "when successfully generated the invoice" do
        it "deletes the invoice_generation_errors" do
          expect { finalize_service.call }.to change(invoice.error_details.invoice_generation_error, :count).by(-1)
        end
      end

      context "when failed to generate the invoice" do
        before do
          allow(Invoices::RefreshDraftService).to receive(:call).and_return(Invoices::RefreshDraftService::Result.new.service_failure!(code: "code", message: "message"))
        end

        it "does not delete the invoice_generation_errors" do
          expect { finalize_service.call }.to raise_error(BaseService::ServiceFailure)
          expect(invoice.error_details.invoice_generation_error).to be_present
        end
      end

      context "when the backtrace is related to the billing entity" do
        let(:backtrace) do
          [
            "/app/app/models/invoice.rb:589:in 'Invoice#generate_billing_entity_sequential_id'",
            "/app/app/models/invoice.rb:568:in..."
          ]
        end

        it "deletes the invoice_generation_errors" do
          expect { finalize_service.call }.to change(invoice.error_details.invoice_generation_error, :count).by(-1)
        end
      end
    end

    context "with concurrent finalize requests", transaction: false do
      let(:invoices) { Array.new(2) { Invoice.find(invoice.id) } }

      before do
        allow(Invoices::CreateInvoiceSubscriptionService).to receive(:call).and_wrap_original do |original, *args, **kwargs|
          original.call(*args, **kwargs).tap { sleep 0.2 }
        end
      end

      it "serializes requests and finalizes the invoice once" do
        errors = Concurrent::Array.new
        results = Concurrent::Array.new

        threads = invoices.map do |current_invoice|
          Thread.new do
            results << described_class.call(invoice: current_invoice)
          rescue => e
            errors << e
          ensure
            ActiveRecord::Base.connection_pool.release_connection
          end
        end

        threads.each(&:join)

        expect(results.count(&:success?)).to eq(2)
        expect(errors).to be_empty
        expect(invoice.reload.invoice_subscriptions.where(subscription:).count).to eq(1)
        expect(invoice).to be_finalized
      end
    end
  end
end
