# frozen_string_literal: true

require "rails_helper"

RSpec.describe Fees::UpdateService do
  subject(:update_service) { described_class.new(fee:, params:) }

  let(:charge) { create(:standard_charge) }
  let(:old_date) { Time.current - 3.days }
  let(:fee) { create(:charge_fee, fee_type: "charge", pay_in_advance: true, invoice: nil, charge:, failed_at: old_date, succeeded_at: old_date, refunded_at: old_date) }

  let(:params) { {payment_status:} }
  let(:payment_status) { "succeeded" }

  describe "call" do
    it "updates the fee" do
      result = update_service.call

      expect(result).to be_success

      expect(result.fee.payment_status).to eq("succeeded")
      expect(result.fee.succeeded_at).to be_within(1.minute).of(Time.current)
      expect(result.fee.failed_at).to be_nil
      expect(result.fee.refunded_at).to be_nil
    end

    context "when a subscription charge fee is already paid" do
      let(:fee) do
        create(:charge_fee, charge:, pay_in_advance: true, invoice: nil, payment_status: :succeeded, succeeded_at: old_date)
      end

      it "still refreshes the payment timestamp" do
        freeze_time do
          expect(update_service.call.fee.succeeded_at).to eq(Time.current)
        end
      end
    end

    context "when fee is nil" do
      let(:fee) { nil }

      it "returns a not found failure" do
        result = update_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.message).to eq("fee_not_found")
      end
    end

    context "when fee is part of an invoice" do
      let(:fee) { create(:charge_fee, fee_type: "charge", invoice: create(:invoice)) }

      it "returns a not allowed failure" do
        result = update_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
        expect(result.error.code).to eq("invoiced_fee")
      end
    end

    context "when payment_status is invalid" do
      let(:payment_status) { "foo" }

      it "returns a validation failure" do
        result = update_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:payment_status]).to eq(["value_is_invalid"])
      end
    end

    context "when payment_status is not a string" do
      let(:payment_status) { 1 }

      it "returns a validation failure" do
        result = update_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:payment_status]).to eq(["value_is_invalid"])
        expect(fee.reload).to be_payment_pending
      end
    end

    context "when payment_status is failed" do
      let(:payment_status) { "failed" }

      it "updates the fee" do
        result = update_service.call

        expect(result).to be_success

        expect(result.fee.payment_status).to eq("failed")
        expect(result.fee.failed_at).to be_within(1.minute).of(Time.current)
        expect(result.fee.refunded_at).to be_nil
        expect(result.fee.succeeded_at).to be_nil
      end
    end

    context "when payment_status is refunded" do
      let(:payment_status) { "refunded" }

      it "updates the fee" do
        result = update_service.call

        expect(result).to be_success

        expect(result.fee.payment_status).to eq("refunded")
        expect(result.fee.refunded_at).to be_within(1.minute).of(Time.current)
        expect(result.fee.succeeded_at).to be_nil
        expect(result.fee.failed_at).to be_nil
      end
    end

    context "with a standalone advance product fee" do
      subject(:result) { described_class.call(fee:, params:) }

      let(:payment_status) { "failed" }

      include_examples "a standalone advance fee write"

      context "with a saved periodic regroup", transaction: false do
        let(:organization) { create(:organization, feature_flags: %w[product_catalog late_payment_recovery]) }
        let(:start_at) { Time.utc(2026, 1, 1) }
        let(:end_at) { Time.utc(2026, 2, 1) }
        let(:billing_at) { end_at }
        let(:processed_at) { billing_at }
        let(:contract) { create(:contract, organization:, customer:, started_at: start_at) }
        let(:card) do
          create(:contract_rate_card, organization:, contract:, rate_card:, billing_timezone: "UTC",
            effective_date: start_at.to_date, billing_anchor_date: start_at.to_date)
        end
        let(:fees) do
          create_list(:product_fee, 2, organization:, billing_entity: customer.billing_entity, contract:, contract_rate_card: card,
            rate_card_rate: rate_card.rates.sole, subscription: nil, invoice: nil, pay_in_advance: true, payment_status: :pending,
            properties: {"charges_from_datetime" => start_at.iso8601(6),
                         "charges_to_datetime" => BillingSegment.inclusive_end(end_at).iso8601(6)})
        end
        let(:ready) { Concurrent::CountDownLatch.new(2) }

        before do
          create(:billing_operation, :with_plan, organization:, contract_rate_card: card, action_type: "regroup_paid_fees",
            target_cycle_started_at: start_at, billing_at:, processed_at:)
        end

        context "when the product catalog is disabled" do
          let(:organization) { create(:organization, feature_flags: ["late_payment_recovery"]) }
          let(:fee) { fees.first }
          let(:payment_status) { "succeeded" }

          before { allow(BillingOperations::ScheduleLatePaymentService).to receive(:call!).and_call_original }

          it "records a late payment without calling the recovery scheduler" do
            travel_to(billing_at + 1.minute) { expect(result).to be_success }

            expect(fee.reload).to have_attributes(payment_status: "succeeded", succeeded_at: billing_at + 1.minute)
            expect(BillingOperations::ScheduleLatePaymentService).not_to have_received(:call!)
            expect(card.billing_operations.late_payment).to be_empty
          end
        end

        context "without the late-payment rollout flag" do
          let(:organization) { create(:organization, feature_flags: ["product_catalog"]) }
          let(:fee) { fees.first }
          let(:payment_status) { "succeeded" }

          it "records a late payment without scheduling a recovery" do
            travel_to(billing_at + 1.minute) do
              expect { expect(result).to be_success }.not_to have_enqueued_job(BillingOperations::ProcessJob)
              expect(fee.reload).to have_attributes(payment_status: "succeeded", succeeded_at: Time.current)
            end

            expect(card.billing_operations.late_payment).to be_empty
          end
        end

        %w[failed refunded].each do |status|
          context "when the fee is marked #{status} after the cutoff" do
            let(:payment_status) { status }
            let(:fee) { fees.first }

            it "updates the status without scheduling recovery" do
              travel_to(billing_at + 1.minute) do
                expect { expect(result).to be_success }.not_to have_enqueued_job(BillingOperations::ProcessJob)
              end

              expect(fee.reload).to have_attributes(payment_status:, succeeded_at: nil)
              expect(card.billing_operations.late_payment).to be_empty
            end
          end
        end

        context "when the pending regroup bills later than the live schedule" do
          let(:billing_at) { end_at + 1.day }
          let(:processed_at) { nil }

          it "leaves a payment exactly at the saved cutoff for the periodic regroup" do
            payment = fees.first
            queries = capture_sql do
              travel_to(billing_at) { described_class.call!(fee: payment, params: {payment_status: "succeeded"}) }
            end

            expect(queries.grep(/FROM "rate_phases"/)).to be_empty
            expect(fees.first.reload).to be_payment_succeeded
            expect(card.billing_operations.late_payment).to be_empty
          end
        end

        context "when a saved regroup bills earlier than the live schedule" do
          let(:billing_at) { end_at - 1.day }

          before do
            create(:billing_operation, organization:, contract_rate_card: card, action_type: "regroup_paid_fees",
              target_cycle_started_at: start_at, billing_at: end_at, cancelled_at: billing_at, cancellation_reason: :rate_change)
          end

          it "recovers a payment after the saved cutoff, ignoring cancelled coverage" do
            travel_to(billing_at + 1.minute) { described_class.call!(fee: fees.first, params: {payment_status: "succeeded"}) }

            expect(card.billing_operations.late_payment.pending.sole.billing_at).to eq(billing_at + 1.minute)
          end
        end

        it "schedules a recovery per concurrent payment and invoices both fees once at the same instant" do
          freeze_time
          writers = fees.map do |payment|
            Thread.new do
              ApplicationRecord.connection_pool.with_connection do
                ready.count_down
                raise "payment writer timed out" unless ready.wait(5)

                described_class.call!(fee: payment, params: {payment_status: "succeeded"})
              end
            end
          end
          Timeout.timeout(10) { writers.each(&:value) }

          recoveries = card.billing_operations.late_payment
          expect(recoveries.pending.pluck(:billing_at)).to match_array(fees.map(&:succeeded_at))
          perform_enqueued_jobs(only: BillingOperations::ProcessJob)
          invoice = customer.invoices.sole
          expect(recoveries.completed.pluck(:invoice_id)).to match_array([invoice.id, nil])
          expect(invoice.fees).to match_array(fees)
        ensure
          Timeout.timeout(10) { writers&.each(&:join) }
        end
      end

      context "when recovery scheduling fails" do
        let(:organization) { create(:organization, feature_flags: %w[product_catalog late_payment_recovery]) }
        let(:initial_status) { :pending }
        let(:payment_status) { "succeeded" }
        let(:failure) { BaseResult.new.service_failure!(code: "invalid_billing_schedule", message: "Invalid interval") }

        before do
          allow(BillingOperations::ScheduleLatePaymentService).to receive(:call!).and_raise(failure.error)
        end

        it "rolls back the payment even inside a transaction" do
          ApplicationRecord.transaction do
            expect(result.error).to eq(failure.error)
            expect(fee.reload).to have_attributes(payment_status: "pending", succeeded_at: nil)
          end
        end
      end
    end
  end
end
