# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::RefreshDraftService do
  subject(:refresh_service) { described_class.new(invoice:) }

  describe "#call" do
    let(:status) { :draft }
    let(:invoice) do
      create(
        :invoice,
        status:,
        organization:,
        customer:,
        taxes_amount_cents: 10,
        total_amount_cents: 1000110010,
        taxes_rate: 30,
        fees_amount_cents: 2600,
        sub_total_excluding_taxes_amount_cents: 9900090,
        sub_total_including_taxes_amount_cents: 9900100,
        progressive_billing_credit_amount_cents: 1239000
      )
    end

    let(:started_at) { 1.month.ago.beginning_of_month }
    let(:customer) { create(:customer) }
    let(:organization) { customer.organization }
    let(:billing_entity) { customer.billing_entity }

    let(:subscription) do
      create(
        :subscription,
        customer:,
        organization:,
        subscription_at: started_at,
        started_at:,
        created_at: started_at
      )
    end

    let(:invoice_subscription) { create(:invoice_subscription, invoice:, subscription:, recurring: true) }
    let(:tax) { create(:tax, :applied_to_billing_entity, organization:, rate: 15) }

    before do
      invoice_subscription
      tax
      allow(Invoices::CalculateFeesService).to receive(:call).and_call_original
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
          result = refresh_service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ForbiddenFailure)
        end
      end
    end

    context "when invoice is ready to be finalized" do
      let(:invoice) do
        create(:invoice, status:, organization:, customer:, ready_to_be_refreshed: true)
      end

      it "updates ready_to_be_refreshed to false" do
        expect { refresh_service.call }.to change(invoice, :ready_to_be_refreshed).to(false)
      end
    end

    context "when invoice is finalized" do
      let(:status) { :finalized }

      it "does not refresh it" do
        result = refresh_service.call
        expect(Invoices::CalculateFeesService).not_to have_received(:call)
        expect(result).to be_success
      end
    end

    context "when refreshing upgrading invoice" do
      let(:invoice2) do
        create(:invoice, status:, organization:, customer:)
      end
      let(:invoice_subscription) do
        create(
          :invoice_subscription,
          invoice:,
          subscription:,
          recurring: false,
          invoicing_reason: "subscription_terminating"
        )
      end
      let(:invoice_subscription2) do
        create(
          :invoice_subscription,
          invoice:,
          subscription: subscription2,
          recurring: false,
          invoicing_reason: "subscription_starting"
        )
      end
      let(:invoice_subscription3) do
        create(
          :invoice_subscription,
          invoice: invoice2,
          subscription: subscription2,
          recurring: false,
          invoicing_reason: "subscription_terminating"
        )
      end
      let(:subscription) do
        create(
          :subscription,
          customer:,
          organization:,
          subscription_at: started_at - 1.month,
          started_at: started_at - 1.month,
          created_at: started_at - 1.month,
          terminated_at: started_at,
          status: :terminated
        )
      end
      let(:subscription2) do
        create(
          :subscription,
          customer:,
          organization:,
          subscription_at: started_at,
          started_at:,
          created_at: started_at,
          terminated_at: subscription2_terminated_at,
          previous_subscription_id: subscription.id
        )
      end
      let(:subscription2_terminated_at) { nil }

      before do
        invoice_subscription2
        invoice_subscription3

        subscription2.mark_as_terminated!

        allow(Invoices::CalculateFeesService).to receive(:call).and_return(Invoices::CalculateFeesService::Result.new)

        invoice.update!(created_at: started_at)
      end

      it "correctly creates invoice_subscriptions without duplicating invoicing reason" do
        refresh_service.call

        expect(invoice.reload.invoice_subscriptions.pluck(:invoicing_reason))
          .to match_array(%w[subscription_terminating subscription_starting])
      end

      context "when the new subscription is terminated within the second of the upgrade" do
        let(:subscription2_terminated_at) { started_at + 1.2.seconds }

        it "keeps the persisted invoicing reason of each subscription" do
          result = refresh_service.call

          expect(result).to be_success
          expect(invoice.reload.invoice_subscriptions.pluck(:subscription_id, :invoicing_reason)).to match_array(
            [
              [subscription.id, "subscription_terminating"],
              [subscription2.id, "subscription_starting"]
            ]
          )
        end
      end
    end

    it "regenerates fees" do
      fee = create(:fee, invoice:)
      create(:standard_charge, plan: subscription.plan, charge_model: "standard")

      expect { refresh_service.call }
        .to change { invoice.fees.pluck(:id).include?(fee.id) }.from(true).to(false)
        .and change { invoice.fees.pluck(:created_at).uniq }.to([invoice.created_at])

      expect(invoice.invoice_subscriptions.first.recurring).to be_truthy
    end

    it "assigns credit notes to new created fee" do
      credit_note = create(:credit_note, invoice:)
      fee = create(:fee, invoice:, subscription:)
      create(:credit_note_item, credit_note:, fee:)

      expect { refresh_service.call }.to change { credit_note.reload.items.pluck(:fee_id) }
    end

    context "when refreshing a credit note fails" do
      let(:credit_note) { create(:credit_note, invoice:) }
      let(:fee) { create(:fee, invoice:, subscription:) }
      let(:credit_note_item) { create(:credit_note_item, credit_note:, fee:) }
      let(:failed_result) do
        CreditNotes::RefreshDraftService::Result.new.service_failure!(
          code: "invoice_applied_tax_not_found",
          message: "no matching invoice tax"
        )
      end

      before do
        credit_note_item
        allow(CreditNotes::RefreshDraftService).to receive(:call).and_return(failed_result)
      end

      it "returns the failure and rolls the whole refresh back" do
        result = refresh_service.call

        expect(result).to be(failed_result)
        expect(result).not_to be_success
        expect(result.error.code).to eq("invoice_applied_tax_not_found")
        expect(invoice.reload.fees.pluck(:id)).to eq([fee.id])
        expect(credit_note_item.reload.fee_id).to eq(fee.id)
      end
    end

    it "updates taxes_rate" do
      expect { refresh_service.call }
        .to change { invoice.reload.taxes_rate }.from(30.0).to(15)
    end

    it "recalculates progressive billing amount" do
      expect { refresh_service.call }
        .to change { invoice.reload.progressive_billing_credit_amount_cents }.from(1239000).to(0)
    end

    context "when a progressive billing invoice was finalized in the period" do
      let(:billable_metric) { create(:billable_metric, organization:, aggregation_type: "count_agg") }
      let(:charge) do
        create(:standard_charge, plan: subscription.plan, organization:, billable_metric:, properties: {"amount" => "1"})
      end
      let(:invoice_subscription) do
        create(:invoice_subscription, invoice:, subscription:, recurring: true, timestamp: started_at + 1.month)
      end
      let(:progressive_billing_invoice) do
        create(
          :invoice,
          :progressive_billing_invoice,
          organization:,
          customer:,
          status: :finalized,
          fees_amount_cents: 200,
          issuing_date: started_at + 10.days,
          subscriptions: [subscription]
        ).tap do |pb_invoice|
          pb_invoice.invoice_subscriptions.sole.update!(
            charges_from_datetime: started_at,
            charges_to_datetime: started_at.end_of_month,
            timestamp: started_at + 10.days
          )
        end
      end

      before do
        create_list(
          :event, 3,
          organization:,
          subscription:,
          external_subscription_id: subscription.external_id,
          code: billable_metric.code,
          timestamp: started_at + 5.days
        )
        create(:charge_fee, invoice: progressive_billing_invoice, subscription:, charge:, amount_cents: 200)
        create(
          :charge_fee,
          invoice:,
          subscription:,
          charge:,
          amount_cents: 300,
          precise_coupons_amount_cents: 200,
          progressive_billing_credit_amount_cents: 200
        )
      end

      it "recreates the charge fee with the recomputed progressive billing credit" do
        refresh_service.call

        charge_fee = invoice.reload.fees.charge.sole
        # 3 events x 1.00 = 300 cents of usage, of which 200 were already billed by the progressive billing invoice
        expect(charge_fee.amount_cents).to eq(300)
        expect(charge_fee.progressive_billing_credit_amount_cents).to eq(200)
        expect(charge_fee.precise_coupons_amount_cents).to eq(200)
        expect(invoice.progressive_billing_credit_amount_cents).to eq(200)
        expect(invoice.fees.sum(:progressive_billing_credit_amount_cents)).to eq(200)
      end
    end

    context "when the subscription purchase order number changed after draft creation" do
      let(:subscription) do
        create(
          :subscription,
          customer:,
          organization:,
          subscription_at: started_at,
          started_at:,
          created_at: started_at,
          purchase_order_number: "PO-UPDATED"
        )
      end

      let(:invoice) do
        create(
          :invoice,
          status:,
          organization:,
          customer:,
          purchase_order_number: "PO-ORIGINAL"
        )
      end

      it "keeps the draft invoice purchase order number" do
        refresh_service.call

        expect(invoice.reload.purchase_order_number).to eq("PO-ORIGINAL")
      end
    end

    it_behaves_like "applies invoice_custom_sections" do
      let(:service_call) { refresh_service.call }
    end

    context "when there is a tax_integration set up" do
      let(:integration) { create(:anrok_integration, organization:) }
      let(:integration_customer) { create(:anrok_customer, integration:, customer:) }
      let(:charge) { create(:standard_charge, plan: subscription.plan, charge_model: "standard") }

      before do
        integration_customer
        charge
      end

      context "when taxes are unknown" do
        it "regenerates fees" do
          expect { refresh_service.call }.to change { invoice.fees.count }.from(0).to(1)
        end

        it "sets correct tax status" do
          refresh_service.call

          expect(invoice.reload.tax_status).to eq("pending")
        end

        it "resets invoice values to calculatable before the error" do
          expect { refresh_service.call }.to change(invoice.reload, :taxes_amount_cents).from(10).to(0)
            .and change(invoice, :total_amount_cents).from(1000110010).to(0)
            .and change(invoice, :taxes_rate).from(30.0).to(0)
            .and change(invoice, :fees_amount_cents).from(2600).to(100)
            .and change(invoice, :sub_total_excluding_taxes_amount_cents).from(9900090).to(100)
            .and change(invoice, :sub_total_including_taxes_amount_cents).from(9900100).to(0)
        end
      end
    end

    context "when invoice has other applied invoice_custom_sections" do
      let(:invoice_custom_sections) { create_list(:invoice_custom_section, 4, organization: organization) }
      let(:applied_invoice_custom_sections) { create_list(:applied_invoice_custom_section, 2, invoice: invoice) }

      before do
        applied_invoice_custom_sections
        create(:customer_applied_invoice_custom_section, organization:, billing_entity:, customer:, invoice_custom_section: invoice_custom_sections[0])
        create(:customer_applied_invoice_custom_section, organization:, billing_entity:, customer:, invoice_custom_section: invoice_custom_sections[1])
        create(:customer_applied_invoice_custom_section, organization:, billing_entity:, customer:, invoice_custom_section: invoice_custom_sections[2])
      end

      it "creates new applied_invoice_custom_sections" do
        expect { refresh_service.call }.to change { invoice.reload.applied_invoice_custom_sections.count }.from(2).to(3)
        expect(invoice.applied_invoice_custom_sections.map(&:code)).to match_array(customer.selected_invoice_custom_sections.map(&:code))
      end
    end

    it "flags lifetime usage for refresh" do
      create(:usage_threshold, plan: subscription.plan)

      refresh_service.call

      expect(subscription.reload.lifetime_usage.recalculate_invoiced_usage).to be(true)
    end

    context "with a product catalog invoice" do
      let(:invoice_subscription) { nil }
      let(:tax) { nil }
      let(:customer) { create(:customer, currency: "USD", timezone: "UTC") }
      let(:timestamp) { Time.utc(2026, 2, 1) }
      let(:contract) { create(:contract, organization:, customer:, started_at: Time.utc(2026, 1, 1)) }
      let(:product) { create(:product, :fixed, organization:) }
      let(:rate_card) { create(:rate_card, organization:, product:, currency: "USD") }
      let(:contract_rate_card) do
        create(:contract_rate_card, organization:, contract:, rate_card:, units: 5,
          effective_date: Date.new(2026, 1, 1), billing_anchor_date: Date.new(2026, 1, 1))
      end
      let(:rate_card_rate) do
        create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2025, 1, 1),
          billing_interval_count: 1, billing_interval_unit: "month", rate_properties: {"amount" => "15.00"})
      end
      let(:invoice) do
        create(
          :invoice,
          :draft,
          organization:,
          customer:,
          billing_entity: customer.billing_entity,
          invoice_type: :contract,
          currency: "USD",
          ready_to_be_refreshed: true
        )
      end
      let(:billing_segment) do
        BillingOperations::ResolveSegmentsService.call!(operation:).billing_segments.sole
      end
      let(:operation) do
        create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card:, invoice:,
          action_type: (rate_card.billing_timing == "advance") ? "renew_fixed_advance" : "close_fixed_arrears",
          reason: :periodic_continuation, billing_at: timestamp,
          target_cycle_started_at: (rate_card.billing_timing == "advance") ? timestamp : timestamp - 1.month,
          processed_at: timestamp)
      end
      let(:seed_fee) do
        create(:fee, invoice:, organization:, billing_entity: invoice.billing_entity, subscription: nil,
          contract:, contract_rate_card:, rate_card_rate:, invoiceable: product, fee_type: :product,
          amount_currency: "USD", amount_cents: 7_500, properties: {"timestamp" => timestamp.iso8601})
      end

      before do
        rate_card_rate
        seed_fee
        operation
      end

      it "rebuilds the product fees and totals from the referenced card schedule" do
        result = refresh_service.call

        expect(result).to be_success
        expect(invoice.reload).to have_attributes(
          status: "draft",
          ready_to_be_refreshed: false,
          fees_amount_cents: 7_500,
          total_amount_cents: 7_500
        )
        expect(invoice.fees.sole).to have_attributes(invoiceable: product, amount_cents: 7_500)
      end

      context "with saved fixed pricing inputs" do
        context "when a legacy advance card has only a scheduled quantity" do
          let(:rate_card) { create(:rate_card, :advance, organization:, product:, currency: "USD") }
          let(:contract_rate_card) do
            create(:contract_rate_card, organization:, contract:, rate_card:,
              effective_date: Date.new(2026, 2, 1), billing_anchor_date: Date.new(2026, 2, 1))
          end

          before do
            operation.segments.sole.update!(units: nil)
            contract_rate_card.terms.create!(organization:, units: 12, effective_date: Date.new(2026, 2, 5), application_timing: :next_billing_cycle)
          end

          it "ignores the scheduled quantity when refreshing the original draft" do
            expect(refresh_service.call).to be_success
            expect(invoice.reload.total_amount_cents).to eq(0)
            expect(invoice.fees.sole.units).to eq(0)
          end
        end

        it "refreshes and finalizes a draft created before units were saved" do
          operation.segments.sole.update!(units: nil)

          expect(refresh_service.call).to be_success
          expect(invoice.reload.fees.sole).to have_attributes(units: 5, amount_cents: 7_500)
          expect(Invoices::RefreshDraftAndFinalizeService.call!(invoice:).invoice).to be_finalized
          expect(invoice.reload.fees.sole).to have_attributes(units: 5, amount_cents: 7_500)
        end

        it "keeps the original units and reads the current referenced price" do
          contract_rate_card.terms.sole.update!(units: 9)
          rate_card_rate.update!(rate_properties: {"amount" => "25.00"})

          expect(refresh_service.call).to be_success
          expect(invoice.reload.total_amount_cents).to eq(12_500)
          expect(invoice.fees.sole).to have_attributes(units: 5, amount_cents: 12_500)
        end
      end

      context "with multiple billing segments" do
        let(:second_product) { create(:product, :fixed, organization:) }
        let(:second_rate_card) { create(:rate_card, organization:, product: second_product, currency: "USD") }
        let(:second_contract_rate_card) do
          create(:contract_rate_card, organization:, contract:, rate_card: second_rate_card, units: 2,
            effective_date: Date.new(2026, 1, 1), billing_anchor_date: Date.new(2026, 1, 1))
        end
        let(:second_rate_card_rate) do
          create(:rate_card_rate, organization:, rate_card: second_rate_card, effective_from: Time.utc(2025, 1, 1),
            billing_interval_count: 1, billing_interval_unit: "month", rate_properties: {"amount" => "5.00"})
        end
        let(:second_seed_fee) do
          create(:fee, invoice:, organization:, billing_entity: invoice.billing_entity, subscription: nil,
            contract:, contract_rate_card: second_contract_rate_card, rate_card_rate: second_rate_card_rate,
            invoiceable: second_product, fee_type: :product, amount_currency: "USD", amount_cents: 1000,
            properties: {"timestamp" => timestamp.iso8601})
        end

        before do
          second_seed_fee
          create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card: second_contract_rate_card, invoice:,
            action_type: "close_fixed_arrears", reason: :periodic_continuation, billing_at: timestamp,
            target_cycle_started_at: timestamp - 1.month, processed_at: timestamp)
        end

        it "loads units for all segments in one query" do
          billing_segment
          refresh_service

          refresh_result = nil
          statements = capture_sql { refresh_result = refresh_service.call }

          expect(refresh_result).to be_success
          expect(statements.grep(/FROM "contract_rate_cards_terms"/i).size).to eq(1)
        end
      end

      context "with recurring weighted usage" do
        let(:billable_metric) do
          create(
            :billable_metric,
            organization:,
            aggregation_type: :weighted_sum_agg,
            recurring: true,
            field_name: "value",
            weighted_interval: :seconds
          )
        end
        let(:product) { create(:product, organization:, billable_metric:) }
        let(:closing_snapshot) do
          create(
            :cached_aggregation,
            organization:,
            charge: nil,
            contract:,
            product:,
            external_subscription_id: contract.external_id,
            event_transaction_id: nil,
            timestamp: billing_segment.ended_at,
            current_aggregation: 5
          )
        end

        before do
          create(
            :event,
            organization:,
            customer:,
            external_subscription_id: contract.external_id,
            code: billable_metric.code,
            timestamp: billing_segment.started_at,
            properties: {value: "10"}
          )
          closing_snapshot
        end

        it "refreshes the existing closing snapshot with late weighted usage" do
          result = nil
          expect { result = refresh_service.call }.not_to change(CachedAggregation, :count)

          expect(result).to be_success
          expect(closing_snapshot.reload.current_aggregation).to eq(10)
        end
      end

      context "with a prorated recurring metered card captured in another timezone" do
        let(:seed_fee) { nil }
        let(:timestamp) { Time.utc(2026, 3, 1) }
        let(:billable_metric) { create(:sum_billable_metric, :recurring, organization:, field_name: "quantity") }
        let(:product) { create(:product, :metered, organization:, billable_metric:) }
        let(:rate_card) { create(:rate_card, organization:, product:, currency: "USD", proration: true) }
        let(:rate_card_rate) do
          create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2025, 1, 1), rate_model: "standard",
            billing_interval_count: 1, billing_interval_unit: "month", rate_properties: {"amount" => "1"})
        end
        let(:billing_timezone) { "UTC" }
        let(:contract_rate_card) do
          create(:contract_rate_card, organization:, contract:, rate_card:, billing_timezone:,
            effective_date: Date.new(2026, 1, 1), billing_anchor_date: Date.new(2026, 1, 1))
        end
        let(:operation) do
          create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card:, invoice:,
            action_type: "close_metered_arrears", reason: :periodic_continuation, billing_at: timestamp,
            target_cycle_started_at: Time.utc(2026, 2, 1), processed_at: timestamp)
        end

        before do
          # Feb 10 10:00 UTC is Feb 10 19:00 in Tokyo
          create(:event, organization:, customer:, external_subscription_id: contract.external_id,
            code: billable_metric.code, timestamp: Time.utc(2026, 2, 10, 10), properties: {quantity: 28})
          # The February coverage was planned in UTC, then the customer moved east
          customer.update!(timezone: "Asia/Tokyo")
        end

        it "prorates the refreshed fee on the card's days" do
          expect(refresh_service.call).to be_success
          # 28 units at 100 cents over the 19 UTC days Feb 10..Feb 28 of the 28-day February coverage
          expect(invoice.reload.fees.sole).to have_attributes(invoiceable: product, amount_cents: 28 * 100 * 19 / 28)
        end

        context "with a legacy card without a billing timezone" do
          let(:billing_timezone) { nil }

          it "prorates the refreshed fee on the customer's current days" do
            expect(refresh_service.call).to be_success
            # 28 units over the 20 Tokyo days Feb 10..Mar 1 (the coverage ends Mar 1 09:00 in Tokyo) of 28
            expect(invoice.reload.fees.sole).to have_attributes(amount_cents: 28 * 100 * 20 / 28)
          end
        end
      end

      context "when an operation-owned draft originally has no fees" do
        let(:seed_fee) { nil }
        let(:billable_metric) { create(:billable_metric, organization:, aggregation_type: "count_agg") }
        let(:product) { create(:product, organization:, billable_metric:) }

        before do
          create(:event, organization:, customer:, external_subscription_id: contract.external_id,
            code: billable_metric.code, timestamp: Time.utc(2026, 1, 15))
        end

        it "creates a fee for late usage within the operation's coverage" do
          expect(invoice.fees).to be_empty
          expect(refresh_service.call).to be_success
          expect(invoice.reload.fees.sole).to have_attributes(invoiceable: product, amount_cents: 1_500)
        end
      end

      context "with an early custom advance renewal" do
        let(:timestamp) { Time.utc(2026, 1, 1) }

        let(:billable_metric) do
          create(
            :custom_billable_metric,
            organization:,
            recurring: true,
            custom_aggregator: <<~RUBY
              def aggregate(event, previous_state, _aggregation_properties)
                value = BigDecimal(event.properties['value'].to_s)
                {total_units: previous_state[:total_units] + value, amount: previous_state[:amount] + value}
              end
            RUBY
          )
        end
        let(:product) { create(:product, organization:, billable_metric:) }
        let(:rate_card) { create(:rate_card, organization:, product:, currency: "USD", billing_timing: :advance) }

        before do
          create(
            :event,
            organization:,
            customer:,
            external_subscription_id: contract.external_id,
            code: billable_metric.code,
            timestamp: billing_segment.started_at + 1.second,
            properties: {value: "10"}
          )
        end

        it "excludes post-renewal usage without persisting a closing snapshot" do
          expect(refresh_service.call).to be_success
          expect(invoice.fees).to be_empty
          expect(CachedAggregation.where(contract:, product:, timestamp: billing_segment.ended_at)).to be_empty
        end
      end

      it "hard-deletes the previous draft fees and their applied taxes" do
        previous_fee = create(
          :fee,
          invoice:,
          organization:,
          billing_entity: invoice.billing_entity,
          subscription: nil,
          contract:,
          contract_rate_card:,
          rate_card_rate:,
          fee_type: :product,
          invoiceable: product,
          amount_currency: "USD"
        )
        applied_tax = create(:fee_applied_tax, fee: previous_fee, organization:)

        expect(refresh_service.call).to be_success
        expect(Fee.unscoped.exists?(previous_fee.id)).to be(false)
        expect(Fee::AppliedTax.exists?(applied_tax.id)).to be(false)
      end

      it "applies the shared custom section and wallet refresh steps" do
        invoice_custom_section = create(:invoice_custom_section, organization:)
        create(
          :customer_applied_invoice_custom_section,
          organization:,
          billing_entity:,
          customer:,
          invoice_custom_section:
        )
        create(:wallet, organization:, customer:)

        expect { refresh_service.call }
          .to change { invoice.reload.applied_invoice_custom_sections.count }.from(0).to(1)

        expect(customer.reload.awaiting_wallet_refresh).to be(true)
      end

      context "when the invoice bills a contract with a catalog wallet" do
        let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
        let(:customer) { create(:customer, organization:, currency: "USD", timezone: "UTC") }
        let(:wallet_attributes) { {} }

        before { create(:catalog_wallet, organization:, customer:, contract:, **wallet_attributes) }

        it "flags the contract for the clock without enqueueing a refresh" do
          expect { refresh_service.call }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

          expect(invoice.reload.total_amount_cents).to eq(7_500)
          expect(contract.reload.awaiting_wallet_refresh).to be(true)
          expect(customer.reload.awaiting_wallet_refresh).to be(false)
        end

        context "when catalog wallets are disabled" do
          let(:organization) { create(:organization, feature_flags: %w[product_catalog]) }

          it "does not flag the contract" do
            expect { refresh_service.call }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

            expect(invoice.reload.total_amount_cents).to eq(7_500)
            expect(contract.reload.awaiting_wallet_refresh).to be(false)
          end
        end

        context "when the contract only has a terminated wallet" do
          let(:wallet_attributes) { {terminated_at: Time.current} }

          it "does not flag the contract" do
            expect { refresh_service.call }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

            expect(contract.reload.awaiting_wallet_refresh).to be(false)
          end
        end

        context "when the refresh keeps the total" do
          let(:invoice) do
            create(
              :invoice,
              :draft,
              organization:,
              customer:,
              billing_entity: customer.billing_entity,
              invoice_type: :contract,
              currency: "USD",
              ready_to_be_refreshed: true,
              total_amount_cents: 7_500
            )
          end

          it "flags the contract, as the amounts can move between its wallets" do
            expect { refresh_service.call }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

            expect(invoice.reload.total_amount_cents).to eq(7_500)
            expect(contract.reload.awaiting_wallet_refresh).to be(true)
          end
        end
      end

      context "when finalizing" do
        let(:refresh_service) { described_class.new(invoice:, context: :finalize) }

        it "computes the final amounts without changing the invoice status" do
          result = refresh_service.call

          expect(result).to be_success
          expect(invoice.reload).to have_attributes(status: "draft", total_amount_cents: 7_500)
        end
      end

      context "when the invoice finalization job runs" do
        subject(:finalization_result) { Invoices::RefreshDraftAndFinalizeService.call(invoice:) }

        it "refreshes the product fees before finalizing the invoice" do
          expect(finalization_result).to be_success
          expect(invoice.reload).to have_attributes(status: "finalized", total_amount_cents: 7_500)
          expect(invoice.fees.sole).to have_attributes(invoiceable: product, amount_cents: 7_500)
        end
      end

      context "with a HubSpot integration" do
        let(:integration) { create(:hubspot_integration, organization:, sync_invoices: true) }

        before { create(:hubspot_customer, integration:, customer:, organization:) }

        it "enqueues the shared invoice update job after the commit" do
          expect { refresh_service.call }
            .to have_enqueued_job_after_commit(Integrations::Aggregator::Invoices::Hubspot::UpdateJob)
            .with(invoice:)
        end
      end

      context "when fee recomputation fails" do
        let(:original_fee) do
          create(
            :fee,
            invoice:,
            organization:,
            billing_entity: invoice.billing_entity,
            amount_cents: 1_000
          )
        end
        let(:compute_result) do
          BillingOperations::ComputeInvoiceService::Result.new.tap do |service_result|
            service_result.validation_failure!(errors: {base: ["invalid"]})
          end
        end

        before do
          original_fee
          invoice.update!(fees_amount_cents: 1_000, total_amount_cents: 1_000)
          allow(BillingOperations::ComputeInvoiceService).to receive(:call!).and_raise(compute_result.error)
        end

        it "returns the invoice refresh failure and rolls back the reset" do
          result = refresh_service.call

          expect(result).to be_a(described_class::Result)
          expect(result).to be_failure
          expect(invoice.reload).to have_attributes(
            ready_to_be_refreshed: true,
            fees_amount_cents: 1_000,
            total_amount_cents: 1_000
          )
          expect(original_fee.reload).not_to be_discarded
        end
      end
    end
  end
end
