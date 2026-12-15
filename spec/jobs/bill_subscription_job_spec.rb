# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillSubscriptionJob do
  before_all do
    create_default(:organization)
    create_default(:customer)
    create_default(:plan)
  end

  let(:subscriptions) { [create(:subscription)] }
  let(:timestamp) { Time.zone.now.to_i }

  let(:invoice) { nil }
  let(:invoicing_reason) { :subscription_starting }
  let(:result) { Invoices::SubscriptionService::Result.new }

  before do
    allow(Invoices::SubscriptionService).to receive(:call)
      .with(subscriptions:, timestamp:, invoicing_reason:, invoice:, skip_charges: false)
      .and_return(result)
  end

  describe "#perform" do
    it "calls the invoices create service" do
      described_class.perform_now(subscriptions, timestamp, invoicing_reason:)

      expect(Invoices::SubscriptionService).to have_received(:call)
    end

    context "when result is a failure" do
      let(:result) do
        result = Invoices::SubscriptionService::Result.new
        result.invoice = invoice
        result.single_validation_failure!(error_code: "error")
      end

      it "raises an error" do
        expect do
          described_class.perform_now(subscriptions, timestamp, invoicing_reason:)
        end.to raise_error(BaseService::FailedResult)

        expect(Invoices::SubscriptionService).to have_received(:call)
      end

      context "with a previously created invoice" do
        let_it_be(:invoice) { create(:invoice, :generating) }

        it "raises an error" do
          expect do
            described_class.perform_now(subscriptions, timestamp, invoicing_reason:, invoice:)
          end.to raise_error(BaseService::FailedResult)

          expect(Invoices::SubscriptionService).to have_received(:call)
        end

        it "creates an ErrorDetail" do
          expect do
            described_class.perform_now(subscriptions, timestamp, invoicing_reason:, invoice:)
          end.to raise_error(BaseService::FailedResult).and change(invoice.error_details.invoice_generation_error, :count)
            .from(0).to(1)
        end
      end

      context "when a generating invoice is attached to the result" do
        let(:result_invoice) { create(:invoice, :generating) }

        before { result.invoice = result_invoice }

        it "retries the job with the invoice" do
          described_class.perform_now(subscriptions, timestamp, invoicing_reason:)

          expect(Invoices::SubscriptionService).to have_received(:call)

          expect(described_class).to have_been_enqueued
            .with(subscriptions, timestamp, invoicing_reason:, invoice: result_invoice, skip_charges: false)
        end
      end

      context "when a not generating invoice is attached to the result" do
        let_it_be(:result_invoice) { create(:invoice, :draft) }

        before { result.invoice = result_invoice }

        it "raises an error" do
          expect do
            described_class.perform_now(subscriptions, timestamp, invoicing_reason:)
          end.to raise_error(BaseService::FailedResult)

          expect(Invoices::SubscriptionService).to have_received(:call)
        end

        it "creates an invoice generation error_detail" do
          expect do
            described_class.perform_now(subscriptions, timestamp, invoicing_reason:)
          end.to raise_error(BaseService::FailedResult)

          expect(ErrorDetail.invoice_generation_error.size).to eq(1)
          expect(result_invoice.error_details.invoice_generation_error.count).to eq(1)
        end
      end
    end
  end

  context "when the retry fails because the database connection was lost" do
    let_it_be(:invoice) { create(:invoice, :generating) }

    let(:result) do
      result = Invoices::SubscriptionService::Result.new
      result.invoice = invoice
      result.fail_with_error!(ActiveRecord::ConnectionFailed.new("server closed the connection unexpectedly"))
    end

    it "raises without recording a generation error, so the retry clock bills the invoice again" do
      expect do
        described_class.perform_now(subscriptions, timestamp, invoicing_reason:, invoice:)
      end.to raise_error(ActiveRecord::ConnectionFailed)

      expect(invoice.error_details.invoice_generation_error.count).to eq(0)
      expect(invoice.reload).to be_generating
    end
  end

  describe "payment term split" do
    let(:customer) { create(:customer) }
    let(:subscription1) { create(:subscription, customer:) }
    let(:subscription2) { create(:subscription, customer:) }
    let(:subscriptions) { [subscription1, subscription2] }

    let(:splits) { Yabeda.payment_terms.splits_total }

    before { allow(splits).to receive(:increment) }

    context "when the service reports mixed payment terms" do
      let(:result) do
        result = Invoices::SubscriptionService::Result.new
        result.payment_term_groups = [[subscription1], [subscription2]]
        result.validation_failure!(errors: {payment_term: ["mixed_payment_terms"]})
      end

      before { allow(Invoices::SubscriptionService).to receive(:call).and_return(result) }

      it "splits into one job per term group" do
        described_class.perform_now(subscriptions, timestamp, invoicing_reason:)

        expect(described_class).to have_been_enqueued.with([subscription1], timestamp, invoicing_reason:)
        expect(described_class).to have_been_enqueued.with([subscription2], timestamp, invoicing_reason:)
        expect(splits).to have_received(:increment).with({invoicing_reason: invoicing_reason.to_s})
      end

      it "neither raises nor records a generation error" do
        expect { described_class.perform_now(subscriptions, timestamp, invoicing_reason:) }
          .not_to raise_error

        expect(ErrorDetail.invoice_generation_error.count).to eq(0)
      end

      it "gives each child the lock key a direct enqueue of its group would have" do
        described_class.perform_now(subscriptions, timestamp, invoicing_reason:)

        children = enqueued_jobs.map { |job| described_class.new(*ActiveJob::Arguments.deserialize(job[:args])) }
        expected = [[subscription1], [subscription2]].map do |group|
          described_class.new(group, timestamp, invoicing_reason:).lock_key_arguments
        end

        expect(children.map(&:lock_key_arguments)).to match_array(expected)
      end

      context "when the parent job skips charges" do
        it "forwards skip_charges to every child" do
          described_class.perform_now(subscriptions, timestamp, invoicing_reason:, skip_charges: true)

          expect(described_class).to have_been_enqueued.with([subscription1], timestamp, invoicing_reason:, skip_charges: true)
          expect(described_class).to have_been_enqueued.with([subscription2], timestamp, invoicing_reason:, skip_charges: true)
        end
      end
    end

    context "when a subscription term changes after the group was enqueued" do
      let(:customer) { create(:customer, payment_term: {term_type: "net", days: 30}) }

      before do
        allow(Invoices::SubscriptionService).to receive(:call).and_call_original
        subscriptions
        subscription1.update!(payment_term: {term_type: "end_of_month"})
      end

      it "splits by the current terms instead of failing" do
        expect { described_class.perform_now(subscriptions, timestamp, invoicing_reason:) }.not_to raise_error

        expect(described_class).to have_been_enqueued.with([subscription1], timestamp, invoicing_reason:)
        expect(described_class).to have_been_enqueued.with([subscription2], timestamp, invoicing_reason:)
        expect(Invoice.where(customer:).count).to eq(0)
      end
    end

    context "when the service bills the group" do
      before do
        result.invoice = create(:invoice, customer:)
        allow(Invoices::SubscriptionService).to receive(:call).and_return(result)
      end

      it "does not split" do
        described_class.perform_now(subscriptions, timestamp, invoicing_reason:)

        expect(described_class).not_to have_been_enqueued
        expect(splits).not_to have_received(:increment)
      end
    end
  end

  describe "#lock_key_arguments" do
    let_it_be(:customer) { create(:customer, timezone: "Europe/Paris") }
    let(:subscription) { create(:subscription, customer:) }
    let(:subscriptions) { [subscription] }

    context "when subscriptions are empty" do
      let(:subscriptions) { [] }
      let(:timestamp) { Time.zone.parse("2024-01-15 10:00:00 UTC").to_i }

      it "returns arguments unchanged" do
        job = described_class.new(subscriptions, timestamp, invoicing_reason: :subscription_periodic)

        expect(job.lock_key_arguments).to eq(
          [[], timestamp, {invoicing_reason: :subscription_periodic}]
        )
      end
    end

    it "normalizes the timestamp to the date in customer timezone" do
      timestamp = Time.zone.parse("2024-01-15 10:00:00 UTC").to_i

      job = described_class.new(subscriptions, timestamp, invoicing_reason: :subscription_periodic)

      expected_date = Time.zone.parse("2024-01-15T11:00:00+01:00").to_date
      expect(job.lock_key_arguments).to eq(
        [subscriptions, expected_date, {invoicing_reason: :subscription_periodic}]
      )
    end

    it "returns the same lock key for different timestamps on the same day in customer timezone" do
      first_billing_batch_timestamp = Time.zone.parse("2024-01-15 23:00:00 UTC").to_i
      second_billing_batch_timestamp = Time.zone.parse("2024-01-16 00:00:00 UTC").to_i

      morning_job = described_class.new(subscriptions, first_billing_batch_timestamp, invoicing_reason: :subscription_periodic)
      evening_job = described_class.new(subscriptions, second_billing_batch_timestamp, invoicing_reason: :subscription_periodic)
      expect(morning_job.lock_key_arguments).to eq(evening_job.lock_key_arguments)
    end

    it "returns different lock keys for timestamps on different days in customer timezone" do
      first_day_batch_timestamp = Time.zone.parse("2024-01-15 00:00:00 UTC").to_i
      second_day_batch_timestamp = Time.zone.parse("2024-01-15 23:00:00 UTC").to_i

      late_night_job = described_class.new(subscriptions, first_day_batch_timestamp, invoicing_reason: :subscription_periodic)
      after_midnight_job = described_class.new(subscriptions, second_day_batch_timestamp, invoicing_reason: :subscription_periodic)
      expect(late_night_job.lock_key_arguments).not_to eq(after_midnight_job.lock_key_arguments)
    end

    it "returns different lock keys for different subscriptions" do
      timestamp = Time.zone.parse("2024-01-15 10:00:00 UTC").to_i
      other_subscription = create(:subscription, customer:)

      job1 = described_class.new([subscription], timestamp, invoicing_reason: :subscription_periodic)
      job2 = described_class.new([other_subscription], timestamp, invoicing_reason: :subscription_periodic)

      expect(job1.lock_key_arguments).not_to eq(job2.lock_key_arguments)
    end

    it "returns different lock keys for different invoicing reasons" do
      timestamp = Time.zone.parse("2024-01-15 10:00:00 UTC").to_i

      job1 = described_class.new(subscriptions, timestamp, invoicing_reason: :subscription_periodic)
      job2 = described_class.new(subscriptions, timestamp, invoicing_reason: :subscription_starting)

      expect(job1.lock_key_arguments).not_to eq(job2.lock_key_arguments)
    end
  end

  describe "retry_on" do
    [
      [BaseLockService::FailedToAcquireLock.new("customer-1-prepaid_credit"), 25],
      [ActiveRecord::StaleObjectError.new("Attempted to update a stale object: Wallet."), 25],
      [Sequenced::SequenceError.new("Sequenced::SequenceError"), 15]
    ].each do |error, attempts|
      error_class = error.class

      context "when a #{error_class} error is raised" do
        before do
          allow(Invoices::SubscriptionService).to receive(:call).and_raise(error)
        end

        it "raises a #{error_class.name} error and retries" do
          assert_performed_jobs(attempts, only: [described_class]) do
            expect do
              described_class.perform_later(subscriptions, timestamp, invoicing_reason:)
            end.to raise_error(error_class)
          end
        end
      end
    end
  end
end
