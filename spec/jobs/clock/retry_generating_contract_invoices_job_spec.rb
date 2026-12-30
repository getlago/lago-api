# frozen_string_literal: true

require "rails_helper"

RSpec.describe Clock::RetryGeneratingContractInvoicesJob, job: true do
  subject(:perform_job) { described_class.perform_now }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:, timezone: "UTC") }
  let(:started_at) { Time.utc(2026, 1, 1) }
  let(:billing_at) { Time.utc(2026, 2, 1) }
  let(:contract) { create(:contract, organization:, customer:, started_at:) }
  let(:card) do
    create(:contract_rate_card, organization:, contract:, rate_card:, units: 1, next_billing_at: billing_at,
      effective_date: started_at.to_date, billing_anchor_date: started_at.to_date)
  end

  around { |example| travel_to(billing_at) { example.run } }

  it_behaves_like "a unique job" do
    let(:job_args) { [] }

    before { described_class.unlock! }
    after { described_class.unlock! }
  end

  context "with a saved invoice" do
    let(:rate_card) { create(:rate_card, organization:) }
    let(:invoice_type) { :contract }
    let(:created_at) { 2.hours.ago }
    let(:processed_at) { created_at }
    let(:invoice) { create(:invoice, :generating, organization:, customer:, invoice_type:, created_at:) }
    let(:operation) do
      create(:billing_operation, organization:, customer:, contract_rate_card: card, invoice:, processed_at:)
    end

    before { operation }

    context "with multiple batches of invoices" do
      let(:batch_size) { 1 }
      let(:other_customer) { create(:customer, organization:) }
      let(:other_contract) { create(:contract, customer: other_customer, organization:) }
      let(:other_card) { create(:contract_rate_card, organization:, contract: other_contract) }
      let(:second_invoice) { create(:invoice, :generating, organization:, customer:, invoice_type:, created_at:) }
      let(:other_created_at) { created_at }
      let(:other_invoice) { create(:invoice, :generating, organization:, customer: other_customer, invoice_type:, created_at: other_created_at) }

      before do
        stub_const("#{described_class}::BATCH_SIZE", batch_size)
        create(:invoice, :generating, organization:, customer:, invoice_type: :advance_charges, created_at: 3.hours.ago)
        create(:billing_operation, organization:, customer:, contract_rate_card: card, invoice: second_invoice, processed_at:)
        create(:billing_operation, organization:, customer: other_customer, contract_rate_card: other_card, invoice: other_invoice, processed_at:)
      end

      it "continues past an unlinked invoice and dispatches each customer once when timestamps match" do
        perform_job

        expect(BillingOperations::ProcessJob).to have_been_enqueued.with(customer.id, recovery_only: true).once
        expect(BillingOperations::ProcessJob).to have_been_enqueued.with(other_customer.id, recovery_only: true).once
      end

      context "when the last batch is incomplete" do
        let(:batch_size) { 3 }
        let(:other_created_at) { 1.hour.ago }

        it "includes the invoice at the one-hour cutoff" do
          expect { perform_job }.to have_enqueued_job(BillingOperations::ProcessJob).with(other_customer.id, recovery_only: true).once
        end

        context "when the second batch times out" do
          before do
            eligible = Invoice.ready_for_contract_finalization
            allow(Invoice).to receive(:ready_for_contract_finalization).and_invoke(
              -> { eligible },
              -> { raise ActiveRecord::StatementTimeout }
            )
          end

          it "keeps the first batch queued" do
            expect { perform_job }.to raise_error(ActiveRecord::StatementTimeout)
            expect(BillingOperations::ProcessJob).to have_been_enqueued.with(customer.id, recovery_only: true).once
          end
        end
      end
    end

    context "when the invoice is less than an hour old" do
      let(:created_at) { 1.hour.ago + 1.second }

      it { expect { perform_job }.not_to have_enqueued_job(BillingOperations::ProcessJob) }
    end

    context "when the operation hasn't completed" do
      let(:processed_at) { nil }

      it { expect { perform_job }.not_to have_enqueued_job(BillingOperations::ProcessJob) }
    end

    context "when the advance charge invoice has no contract operation" do
      let(:invoice_type) { :advance_charges }
      let(:operation) { nil }

      before { invoice }

      it { expect { perform_job }.not_to have_enqueued_job(BillingOperations::ProcessJob) }
    end

    context "when the invoice is for a subscription" do
      let(:invoice_type) { :subscription }

      it { expect { perform_job }.not_to have_enqueued_job(BillingOperations::ProcessJob) }
    end

    context "when the customer has been discarded" do
      before { customer.discard! }

      it { expect { perform_job }.not_to have_enqueued_job(BillingOperations::ProcessJob) }
    end

    context "when billing is paused" do
      include_context "with self-serve enabled"

      let(:organization) { create(:organization, :deactivated) }

      it { expect { perform_job }.not_to have_enqueued_job(BillingOperations::ProcessJob) }
    end

    context "when the organization is pending deletion" do
      let(:organization) { create(:organization, deletion_requested_at: 1.hour.ago) }

      context "when the customer has an active contract and a final charge on another contract" do
        let(:ended_contract) { create(:contract, :terminated, organization:, customer:, started_at:, terminated_at: billing_at) }
        let(:product) { create(:product, :fixed, organization:) }
        let(:arrears_rate_card) { create(:rate_card, organization:, product:, billing_timing: "arrears", currency: "USD") }
        let(:ended_card) do
          create(:contract_rate_card, organization:, contract: ended_contract, rate_card: arrears_rate_card, units: 1,
            effective_date: started_at.to_date, billing_anchor_date: started_at.to_date, next_billing_at: billing_at)
        end
        let(:final_charge) do
          create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card: ended_card,
            action_type: "close_fixed_arrears", reason: :contract_termination, billing_at:, target_cycle_started_at: started_at)
        end

        before do
          create(:rate_card_rate, organization:, rate_card: arrears_rate_card, effective_from: started_at, rate_properties: {"amount" => "31"})
          final_charge
        end

        it "recovers the invoice and leaves the final charge for regular billing" do
          perform_enqueued_jobs(only: [BillingOperations::ProcessJob]) { perform_job }

          expect(invoice.reload).to be_finalized
          expect(customer.invoices.ids).to eq([invoice.id])
          expect(final_charge.reload).to have_attributes(processed_at: nil, invoice_id: nil)
          expect(ended_card.reload.next_billing_at).to eq(billing_at)
          expect(enqueued_jobs(only: [BillingOperations::ProcessJob])).to be_empty

          BillingOperations::ProcessJob.perform_now(customer.id)

          expect(final_charge.reload.invoice).to have_attributes(status: "finalized", total_amount_cents: 3100)
          expect(customer.invoices.count).to eq(2)
        end
      end

      context "when the contract has ended" do
        let(:contract) { create(:contract, :terminated, organization:, customer:, started_at:, terminated_at: 30.minutes.ago) }
        let(:other_customer) { create(:customer, organization:) }

        before do
          create(:contract, organization:, customer: other_customer, started_at:)
          create(:contract_recurring_aggregation_snapshot, organization:, contract:)
        end

        it "recovers the invoice even if another customer still has an active contract" do
          perform_enqueued_jobs(only: [BillingOperations::ProcessJob]) { perform_job }

          expect(invoice.reload).to be_finalized
          expect(ContractRecurringAggregationSnapshot.where(contract:)).to be_empty
        end
      end
    end

    context "when the operation belongs to another organization" do
      let(:other_organization) { create(:organization) }

      before do
        customer.update!(organization: other_organization)
        invoice.update!(organization: other_organization)
      end

      it { expect { perform_job }.not_to have_enqueued_job(BillingOperations::ProcessJob) }
    end

    context "when the customer belongs to another organization" do
      let(:other_organization) { create(:organization) }

      before { customer.update!(organization: other_organization) }

      it { expect { perform_job }.not_to have_enqueued_job(BillingOperations::ProcessJob) }
    end
  end

  context "when finalization fails after billing" do
    let(:rate) do
      create(:rate_card_rate, organization:, rate_card:, effective_from: started_at, rate_properties: {"amount" => "28"})
    end
    let(:operation) do
      create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card: card,
        action_type: card.periodic_billing_action, reason: :periodic_continuation, billing_at:, target_cycle_started_at: started_at)
    end

    before do
      rate
      operation
      allow(Invoices::TransitionToFinalStatusService).to receive(:call!).and_wrap_original do |transition, invoice:|
        # Fail after the status update, before the transaction opened by finalized! commits.
        allow(invoice).to receive(:save!).and_wrap_original do |save|
          save.call
          raise "finalization failed" if invoice.reload.finalized?
        end
        transition.call(invoice:)
      end
    end

    def process_with_failed_finalization
      expect { BillingOperations::ProcessJob.perform_now(customer.id) }.to raise_error("finalization failed")
      expect(BillingOperations::ProcessJob).not_to have_been_enqueued
      allow(Invoices::TransitionToFinalStatusService).to receive(:call!).and_call_original
      invoice = customer.invoices.sole
      expect(invoice).to be_generating
      invoice
    end

    def expect_original_billing(invoice, fee_id)
      expect(customer.invoices.ids).to eq([invoice.id])
      expect(invoice.fees.ids).to eq([fee_id])
      expect(customer.billing_operations.ids).to eq([operation.id])
      expect(operation.reload).to have_attributes(invoice_id: invoice.id, processed_at: billing_at)
      expect(card.reload.next_billing_at).to eq(Time.utc(2026, 3, 1))
    end

    shared_examples "recovering the original invoice" do
      it "finishes the invoice without billing again or waiting for the next renewal" do
        invoice = process_with_failed_finalization
        fee_id = invoice.fees.sole.id
        expect_original_billing(invoice, fee_id)

        travel 1.hour
        expect { perform_job }.to have_enqueued_job(BillingOperations::ProcessJob).with(customer.id, recovery_only: true).once
        perform_all_enqueued_jobs(only: [BillingOperations::ProcessJob])

        expect(invoice.reload).to be_finalized
        expect_original_billing(invoice, fee_id)
        expect { described_class.perform_now }.not_to have_enqueued_job(BillingOperations::ProcessJob)
      end

      context "when the organization is deactivated after recovery is queued" do
        include_context "with self-serve enabled"

        let(:organization) { create(:organization, :self_serve) }
        let(:actor) { create(:user, cs_admin: true) }

        it "keeps the original invoice generating until reactivation with no renewal due" do
          invoice = process_with_failed_finalization
          fee_id = invoice.fees.sole.id
          travel 1.hour
          expect { perform_job }.to have_enqueued_job(BillingOperations::ProcessJob).with(customer.id, recovery_only: true).once

          Organizations::DeactivateService.call!(organization:, actor:, reason: "payment_overdue")
          perform_all_enqueued_jobs(only: [BillingOperations::ProcessJob])

          expect(invoice.reload).to be_generating
          expect_original_billing(invoice, fee_id)
          expect(enqueued_jobs(only: [BillingOperations::ProcessJob, Invoices::GenerateDocumentsJob, Payments::ManualCreateJob])).to be_empty

          Organizations::ReactivateService.call!(organization:, actor:, note: "Resume billing")
          perform_enqueued_jobs(only: [BillingOperations::ProcessJob]) { described_class.perform_now }

          expect(invoice.reload).to be_finalized
          expect_original_billing(invoice, fee_id)
          expect(Invoices::GenerateDocumentsJob).to have_been_enqueued.once
          expect { described_class.perform_now }.not_to have_enqueued_job(BillingOperations::ProcessJob)
        end
      end
    end

    context "when recovery is queued with an advance renewal due" do
      let(:billing_at) { started_at }
      let(:product) { create(:product, :fixed, organization:) }
      let(:rate_card) { create(:rate_card, :advance, organization:, product:, proration: true, currency: "USD") }
      let(:january) { process_with_failed_finalization }
      let(:renewal) { card.billing_operations.pending.sole }

      before do
        january
        travel_to(Time.utc(2026, 2, 1))
        BillingOperations::ScheduleService.call!(customer:)
        renewal
        perform_job
      end

      it "recovers January and bills only one day of February when the organization requests deletion" do
        organization.update!(deletion_requested_at: Time.current)
        perform_all_enqueued_jobs(only: [BillingOperations::ProcessJob])

        expect(january.reload).to be_finalized
        expect(renewal.reload).to have_attributes(processed_at: nil, invoice_id: nil)
        expect(enqueued_jobs(only: [BillingOperations::ProcessJob])).to be_empty

        travel 1.day
        Contracts::TerminateService.call!(contract:)
        perform_all_enqueued_jobs(only: [BillingOperations::ProcessJob])

        expect(renewal.reload.cancelled_at).to be_present
        # January costs $28. One day in February costs $28 / 28 = $1.
        expect(customer.invoices.finalized.order(:created_at).pluck(:total_amount_cents)).to eq([2800, 100])
      end

      context "when billing is paused just before recovery acquires the customer lock" do
        include_context "with self-serve enabled"

        let(:organization) { create(:organization, :self_serve) }
        let(:actor) { create(:user, cs_admin: true) }

        before do
          allow(Customers::LockService).to receive(:call!).and_wrap_original do |lock, **args, &block|
            Organizations::DeactivateService.call!(organization:, actor:, reason: "payment_overdue") if args[:scope] == :billing_schedule
            lock.call(**args, &block)
          end
        end

        it "leaves both the invoice and the renewal untouched" do
          perform_all_enqueued_jobs(only: [BillingOperations::ProcessJob])

          expect(organization.reload).to be_billing_paused
          expect(january.reload).to be_generating
          expect(renewal.reload).to have_attributes(processed_at: nil, invoice_id: nil)
        end
      end

      context "when the customer belongs to a sandbox" do
        include_context "with self-serve enabled"

        let(:production) { create(:organization, :self_serve) }
        let(:organization) { create(:organization, :sandbox, production_organization: production) }
        let(:actor) { create(:user, cs_admin: true) }

        it "waits for reactivation if the sandbox is locked" do
          expect(BillingOperations::ProcessJob).to have_been_enqueued.with(customer.id, recovery_only: true).once
          Organizations::DeactivateService.call!(organization: production, actor:, reason: "fraud")
          perform_all_enqueued_jobs(only: [BillingOperations::ProcessJob])

          expect(january.reload).to be_generating
          expect(renewal.reload.processed_at).to be_nil
          expect { described_class.perform_now }.not_to have_enqueued_job(BillingOperations::ProcessJob)

          Organizations::ReactivateService.call!(organization: production, actor:, note: "Resume billing")
          perform_enqueued_jobs(only: [BillingOperations::ProcessJob]) { described_class.perform_now }

          expect(january.reload).to be_finalized
          expect(renewal.reload).to have_attributes(processed_at: nil, invoice_id: nil)

          BillingOperations::ProcessJob.perform_now(customer.id)
          expect(renewal.reload.invoice).to be_finalized
        end

        it "recovers the invoice if only production billing is paused" do
          Organizations::DeactivateService.call!(organization: production, actor:, reason: "payment_overdue")
          perform_all_enqueued_jobs(only: [BillingOperations::ProcessJob])

          expect(january.reload).to be_finalized
          expect(renewal.reload).to have_attributes(processed_at: nil, invoice_id: nil)
        end
      end
    end

    context "with a contract invoice" do
      let(:product) { create(:product, :fixed, organization:) }
      let(:rate_card) { create(:rate_card, organization:, product:, currency: "USD") }

      include_examples "recovering the original invoice"
    end

    context "with regrouped advance charges" do
      let(:product) { create(:product, organization:) }
      let(:rate_card) do
        create(:rate_card, :advance, organization:, product:, currency: "USD", display_on_invoice: false, regroup_paid_fees: :invoice)
      end
      let(:paid_fee) do
        billing_segment = BillingOperations::ResolveSegmentsService.call!(operation:).billing_segments.sole
        item = Fees::ChargeService::MeteredItem.from_billing_segment(billing_segment:)
        create(:product_fee, :succeeded, invoice: nil, subscription: nil, organization:, billing_entity: customer.billing_entity,
          contract:, contract_rate_card: card, rate_card_rate: rate, invoiceable: product, amount_currency: "USD",
          amount_cents: 500, pay_in_advance: true, succeeded_at: started_at + 1.day, properties: item.filtered_for_charge_boundaries)
      end

      before { paid_fee }

      include_examples "recovering the original invoice"
    end
  end
end
