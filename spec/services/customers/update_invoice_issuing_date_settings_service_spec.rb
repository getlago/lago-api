# frozen_string_literal: true

require "rails_helper"

RSpec.describe Customers::UpdateInvoiceIssuingDateSettingsService do
  subject(:update_service) { described_class.new(customer:, params:) }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:membership) { create_default(:membership) }
  let(:customer) { create(:customer, organization:) }
  let(:params) do
    {
      billing_configuration: {
        subscription_invoice_issuing_date_anchor:,
        subscription_invoice_issuing_date_adjustment:
      },
      invoice_grace_period:
    }
  end

  let(:invoice_grace_period) { 2 }
  let(:subscription_invoice_issuing_date_anchor) { "next_period_start" }
  let(:subscription_invoice_issuing_date_adjustment) { "align_with_finalization_date" }

  describe "#call" do
    let(:invoice_to_be_finalized) do
      create(:invoice, status: :draft, customer:, issuing_date: DateTime.parse("19 Jun 2022").to_date, expected_finalization_date: DateTime.parse("19 Jun 2022").to_date, organization:)
    end

    let(:invoice_to_not_be_finalized) do
      create(:invoice, status: :draft, customer:, issuing_date: DateTime.parse("21 Jun 2022").to_date, expected_finalization_date: DateTime.parse("21 Jun 2022").to_date, organization:)
    end

    before do
      invoice_to_be_finalized
      invoice_to_not_be_finalized
    end

    context "with premium feature", :premium do
      it "updates invoice issuing date settings on customer" do
        update_service.call

        customer.reload

        expect(customer.invoice_grace_period).to eq(2)
        expect(customer.subscription_invoice_issuing_date_anchor).to eq("next_period_start")
        expect(customer.subscription_invoice_issuing_date_adjustment).to eq("align_with_finalization_date")
      end

      it "finalizes corresponding draft invoices" do
        current_date = DateTime.parse("22 Jun 2022")

        travel_to(current_date) do
          result = update_service.call

          expect(result.customer.invoice_grace_period).to eq(2)
          expect(Invoices::FinalizeJob).not_to have_been_enqueued.with(invoice_to_not_be_finalized)
          expect(Invoices::FinalizeJob).to have_been_enqueued.with(invoice_to_be_finalized)
        end
      end

      it "updates issuing_date on draft invoices" do
        current_date = DateTime.parse("22 Jun 2022")

        travel_to(current_date) do
          expect { update_service.call }.to change { invoice_to_not_be_finalized.reload.issuing_date }
            .to(DateTime.parse("23 Jun 2022"))
            .and change { invoice_to_not_be_finalized.reload.payment_due_date }
            .to(DateTime.parse("23 Jun 2022"))
        end
      end

      context "when extending grace for contract drafts with keep_anchor" do
        let(:params) { {invoice_grace_period: 2} }
        let(:customer) { create(:customer, organization:, invoice_grace_period: 1) }
        let(:contract_entity) { create(:billing_entity, organization:, subscription_invoice_issuing_date_adjustment: "keep_anchor") }
        let(:contract) { create(:contract, customer:, organization:, billing_entity: contract_entity) }
        let(:billing_at) { Time.utc(2026, 2, 1) }
        let(:invoice_to_be_finalized) { contract_draft(:periodic_continuation, Date.new(2026, 2, 1)) }
        let(:invoice_to_not_be_finalized) { contract_draft(:contract_termination, Date.new(2026, 2, 2)) }

        def contract_draft(reason, issuing_date)
          invoice = create(:invoice, :draft, customer:, organization:, invoice_type: :contract, billing_entity: contract_entity,
            created_at: billing_at, issuing_date:, expected_finalization_date: Date.new(2026, 2, 2))
          create(:billing_operation, organization:, customer:, invoice:, billing_at:, reason:,
            contract_rate_card: create(:contract_rate_card, organization:, contract:))
          invoice
        end

        it "moves both finalization dates but only the termination issue and due dates" do
          queries = travel_to(billing_at) { capture_sql { described_class.call!(customer:, params:) } }

          expect(queries.grep(/FROM "billing_operations"/).size).to eq(1)
          expect(queries.grep(/FROM "invoice_subscriptions"/)).to be_empty
          expect(invoice_to_be_finalized.reload).to have_attributes(
            issuing_date: Date.new(2026, 2, 1), payment_due_date: Date.new(2026, 2, 1),
            expected_finalization_date: Date.new(2026, 2, 3)
          )
          expect(invoice_to_not_be_finalized.reload).to have_attributes(
            issuing_date: Date.new(2026, 2, 3), payment_due_date: Date.new(2026, 2, 3),
            expected_finalization_date: Date.new(2026, 2, 3)
          )
        end
      end

      context "when the draft invoice has a snapshotted payment term" do
        let(:invoice_to_not_be_finalized) do
          create(:invoice, status: :draft, customer:,
            issuing_date: DateTime.parse("21 Jun 2022").to_date,
            expected_finalization_date: DateTime.parse("21 Jun 2022").to_date,
            organization:,
            payment_term: {term_type: "net", days: 3},
            net_payment_term: 3)
        end

        it "updates issuing_date on draft invoices with payment term" do
          current_date = DateTime.parse("22 Jun 2022")

          travel_to(current_date) do
            expect { update_service.call }.to change { invoice_to_not_be_finalized.reload.issuing_date }
              .to(DateTime.parse("23 Jun 2022"))
              .and change { invoice_to_not_be_finalized.reload.payment_due_date }
              .to(DateTime.parse("26 Jun 2022"))
          end
        end
      end

      context "when the draft invoice has a non-net snapshotted term" do
        let(:invoice_to_not_be_finalized) do
          create(:invoice, status: :draft, customer:,
            issuing_date: DateTime.parse("21 Jun 2022").to_date,
            expected_finalization_date: DateTime.parse("21 Jun 2022").to_date,
            organization:,
            payment_term: {term_type: "end_of_month"},
            net_payment_term: nil)
        end

        it "recomputes the due date from the snapshotted term" do
          current_date = DateTime.parse("22 Jun 2022")

          travel_to(current_date) do
            expect { update_service.call }.to change { invoice_to_not_be_finalized.reload.issuing_date }
              .to(DateTime.parse("23 Jun 2022"))
              .and change { invoice_to_not_be_finalized.reload.payment_due_date }
              .to(DateTime.parse("30 Jun 2022"))
          end
        end
      end

      context "when grace period is the same" do
        let(:invoice_grace_period) { customer.invoice_grace_period }
        let(:subscription_invoice_issuing_date_anchor) {}
        let(:subscription_invoice_issuing_date_adjustment) {}

        it "does not finalize any draft invoices" do
          current_date = DateTime.parse("22 Jun 2022")

          travel_to(current_date) do
            update_service.call

            expect(Invoices::FinalizeJob).not_to have_been_enqueued
          end
        end

        it "does not update issuing_date on draft invoices" do
          current_date = DateTime.parse("22 Jun 2022")

          travel_to(current_date) do
            expect { update_service.call }.not_to change { invoice_to_not_be_finalized.reload.issuing_date }
          end
        end
      end

      context "when clearing grace period" do
        before do
          customer.update(invoice_grace_period: 0)
        end

        let(:invoice_grace_period) { nil }

        it "clears the grace period" do
          expect { update_service.call }.to change(customer, :invoice_grace_period).from(0).to(nil)
        end
      end
    end

    context "without premium feature" do
      it "does not update invoice grace period on customer" do
        update_service.call

        customer.reload

        expect(customer.invoice_grace_period).to eq(nil)
        expect(customer.subscription_invoice_issuing_date_anchor).to eq("next_period_start")
        expect(customer.subscription_invoice_issuing_date_adjustment).to eq("align_with_finalization_date")
      end
    end

    context "with issuing date preferences", :premium do
      let(:recurring) { true }

      before do
        create(:invoice_subscription, invoice: invoice_to_be_finalized, organization:, recurring:)
        create(:invoice_subscription, invoice: invoice_to_not_be_finalized, organization:, recurring:)
      end

      it "loads subscriptions once and reuses the customer across drafts" do
        queries = capture_sql { described_class.call!(customer:, params:) }

        expect(queries.grep(/FROM "invoice_subscriptions"/).size).to eq(1)
        expect(queries.grep(/FROM "billing_operations"/)).to be_empty
        expect(queries.grep(/SELECT "customers".* FROM "customers"/)).to be_empty
      end

      context "with current_period_end + keep_anchor" do
        let(:subscription_invoice_issuing_date_anchor) { "current_period_end" }
        let(:subscription_invoice_issuing_date_adjustment) { "keep_anchor" }
        let(:invoice_grace_period) { 2 }

        it "updates issuing_date on draft invoices" do
          current_date = DateTime.parse("22 Jun 2022")

          travel_to(current_date) do
            expect { update_service.call }.to change { invoice_to_not_be_finalized.reload.issuing_date }
              .to(DateTime.parse("20 Jun 2022"))
              .and change { invoice_to_not_be_finalized.reload.expected_finalization_date }
              .to(DateTime.parse("23 Jun 2022"))
              .and change { invoice_to_not_be_finalized.reload.payment_due_date }
              .to(DateTime.parse("20 Jun 2022"))
          end
        end
      end

      context "with current_period_end + align_with_finalization_date" do
        let(:subscription_invoice_issuing_date_anchor) { "current_period_end" }
        let(:subscription_invoice_issuing_date_adjustment) { "align_with_finalization_date" }
        let(:invoice_grace_period) { 2 }

        it "updates issuing_date on draft invoices" do
          current_date = DateTime.parse("22 Jun 2022")

          travel_to(current_date) do
            expect { update_service.call }.to change { invoice_to_not_be_finalized.reload.issuing_date }
              .to(DateTime.parse("23 Jun 2022"))
              .and change { invoice_to_not_be_finalized.reload.expected_finalization_date }
              .to(DateTime.parse("23 Jun 2022"))
              .and change { invoice_to_not_be_finalized.reload.payment_due_date }
              .to(DateTime.parse("23 Jun 2022"))
          end
        end
      end

      context "with next_period_start + keep_anchor" do
        let(:subscription_invoice_issuing_date_anchor) { "next_period_start" }
        let(:subscription_invoice_issuing_date_adjustment) { "keep_anchor" }
        let(:invoice_grace_period) { 2 }

        it "updates issuing_date on draft invoices" do
          current_date = DateTime.parse("22 Jun 2022")

          travel_to(current_date) do
            expect { update_service.call }.not_to change {
              [
                invoice_to_not_be_finalized.reload.issuing_date,
                invoice_to_not_be_finalized.reload.payment_due_date
              ]
            }

            expect(invoice_to_not_be_finalized.expected_finalization_date).to eq(DateTime.parse("23 Jun 2022"))
          end
        end
      end

      context "with next_period_start + align_with_finalization_date" do
        let(:subscription_invoice_issuing_date_anchor) { "next_period_start" }
        let(:subscription_invoice_issuing_date_adjustment) { "align_with_finalization_date" }
        let(:invoice_grace_period) { 2 }

        it "updates issuing_date on draft invoices" do
          current_date = DateTime.parse("22 Jun 2022")

          travel_to(current_date) do
            expect { update_service.call }.to change { invoice_to_not_be_finalized.reload.issuing_date }
              .to(DateTime.parse("23 Jun 2022"))
              .and change { invoice_to_not_be_finalized.reload.expected_finalization_date }
              .to(DateTime.parse("23 Jun 2022"))
              .and change { invoice_to_not_be_finalized.reload.payment_due_date }
              .to(DateTime.parse("23 Jun 2022"))
          end
        end
      end

      context "with innoice_grace_period set up" do
        let(:customer) { create(:customer, organization:, invoice_grace_period: 3) }

        let(:subscription_invoice_issuing_date_anchor) { "current_period_end" }
        let(:subscription_invoice_issuing_date_adjustment) { "keep_anchor" }
        let(:invoice_grace_period) { 2 }

        it "updates issuing_date on draft invoices" do
          current_date = DateTime.parse("22 Jun 2022")

          travel_to(current_date) do
            expect { update_service.call }.to change { invoice_to_not_be_finalized.reload.issuing_date }
              .to(DateTime.parse("17 Jun 2022"))
              .and change { invoice_to_not_be_finalized.reload.expected_finalization_date }
              .to(DateTime.parse("20 Jun 2022"))
              .and change { invoice_to_not_be_finalized.reload.payment_due_date }
              .to(DateTime.parse("17 Jun 2022"))
          end
        end
      end

      context "with no preferences set on the customer level" do
        let(:billing_entity) do
          create(
            :billing_entity,
            subscription_invoice_issuing_date_anchor: "next_period_start",
            subscription_invoice_issuing_date_adjustment: "keep_anchor",
            invoice_grace_period: 3
          )
        end

        let(:customer) do
          create(
            :customer,
            organization:,
            billing_entity:,
            subscription_invoice_issuing_date_anchor: "current_period_end",
            subscription_invoice_issuing_date_adjustment: "align_with_finalization_date",
            invoice_grace_period: 2
          )
        end

        let(:subscription_invoice_issuing_date_anchor) {}
        let(:subscription_invoice_issuing_date_adjustment) {}
        let(:invoice_grace_period) {}

        it "updates issuing_date on draft invoices based on billing entity settings" do
          current_date = DateTime.parse("22 Jun 2022")

          travel_to(current_date) do
            expect { update_service.call }.to change { invoice_to_not_be_finalized.reload.issuing_date }
              .to(DateTime.parse("19 Jun 2022"))
              .and change { invoice_to_not_be_finalized.reload.expected_finalization_date }
              .to(DateTime.parse("22 Jun 2022"))
              .and change { invoice_to_not_be_finalized.reload.payment_due_date }
              .to(DateTime.parse("19 Jun 2022"))
          end
        end
      end

      context "when invoice is not recurring" do
        let(:recurring) { false }

        let(:subscription_invoice_issuing_date_anchor) { "current_period_end" }
        let(:subscription_invoice_issuing_date_adjustment) { "keep_anchor" }
        let(:invoice_grace_period) { 2 }

        it "ignores all issuing date preferences" do
          current_date = DateTime.parse("22 Jun 2022")

          travel_to(current_date) do
            expect { update_service.call }.to change { invoice_to_not_be_finalized.reload.issuing_date }
              .to(DateTime.parse("23 Jun 2022"))
              .and change { invoice_to_not_be_finalized.reload.expected_finalization_date }
              .to(DateTime.parse("23 Jun 2022"))
              .and change { invoice_to_not_be_finalized.reload.payment_due_date }
              .to(DateTime.parse("23 Jun 2022"))
          end
        end
      end
    end
  end
end
