# frozen_string_literal: true

require "rails_helper"

describe "Regenerate From Voided Invoice Scenarios", :with_pdf_generation_stub, type: :request do
  subject(:regenerate_result) do
    Invoices::RegenerateFromVoidedService.call!(voided_invoice:, fees_params:)
  end

  let(:voided_invoice) { original_invoice }
  let(:organization) { create(:organization) }
  let(:tax) { create(:tax, :applied_to_billing_entity, organization:, rate: 20) }
  let(:customer) { create(:customer, organization:) }
  let(:plan) { create(:plan, organization:, amount_cents: 1000, pay_in_advance: true) }

  let(:subscription) do
    travel_to(DateTime.new(2023, 1, 1)) do
      create_subscription(
        {external_customer_id: customer.external_id,
         external_id: "sub_#{customer.external_id}",
         plan_code: plan.code}
      )
    end

    customer.reload.subscriptions.first
  end

  let(:original_invoice_status) { :voided }
  let(:original_invoice) do
    travel_to(DateTime.new(2023, 1, 15)) { perform_billing }
    invoice = subscription.invoices.first
    invoice.update!(status: original_invoice_status)
    invoice
  end
  let(:fees_params) do
    [
      {
        id: original_fee.id,
        subscription_id: subscription.id,
        invoice_display_name: "new-dis-name",
        units: 10,
        unit_amount_cents: 50.50
      }
    ]
  end

  let(:original_fee) { original_invoice.fees.first }

  # Runs two regenerations of the invoice. The first one pauses before creating its replacement,
  # holding its locks, and resumes only once the second one waits on a row lock.
  def regenerate_concurrently(voided_invoice_id, params)
    first_call = Queue.new
    first_call << true
    paused = Queue.new
    resume = Queue.new

    allow(Invoices::CreateGeneratingService).to receive(:call!).and_wrap_original do |original, *args, **kwargs, &block|
      if first_call.pop(timeout: 0)
        paused << true
        resume.pop
      end

      original.call(*args, **kwargs, &block)
    end

    regenerate = lambda do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          Invoices::RegenerateFromVoidedService.call(voided_invoice: Invoice.find(voided_invoice_id), fees_params: params)
        end
      end
    end

    Timeout.timeout(30) do
      first = regenerate.call
      paused.pop
      second = regenerate.call
      begin
        Timeout.timeout(10) { sleep(0.01) until lock_waits.positive? }
      ensure
        resume << true
      end

      [first.value, second.value]
    end
  end

  describe "#call" do
    before do
      stub_request(:post, organization.webhook_endpoints.first.webhook_url).to_return(status: 200, body: "")
      original_invoice
    end

    it "regenerates invoice with adjusted display name, units and unit amount" do
      regenerated_fee = regenerate_result.invoice.fees.first

      expect(regenerated_fee.invoice_display_name).to eq "new-dis-name"
      expect(regenerated_fee.units).to eq 10
      expect(regenerated_fee.unit_amount_cents).to eq 5050
      expect(regenerated_fee.amount_cents).to eq 10 * 5050
    end

    context "when a unit amount does not fit the bigint columns" do
      let(:fees_params) do
        [{id: original_fee.id, subscription_id: subscription.id, units: 1, unit_amount_cents: "1#{"0" * 15}"}]
      end

      it "returns a validation failure without regenerating the invoice" do
        result = nil
        expect { result = Invoices::RegenerateFromVoidedService.call(voided_invoice:, fees_params:) }
          .not_to change(Invoice, :count)

        expect(result).not_to be_success
        expect(result.error.messages).to eq({unit_amount_cents: ["value_is_out_of_range"]})
      end
    end

    context "when a units-only adjustment gives an amount that does not fit the bigint columns" do
      let(:fees_params) do
        [{id: original_fee.id, subscription_id: subscription.id, units: "1#{"0" * 21}"}]
      end

      it "returns a validation failure without regenerating the invoice" do
        result = nil
        expect { result = Invoices::RegenerateFromVoidedService.call(voided_invoice:, fees_params:) }
          .not_to change(Invoice, :count)

        expect(result).not_to be_success
        expect(result.error.messages).to eq({units: ["value_is_out_of_range"]})
      end
    end

    context "when the invoice is not voided" do
      subject(:result) { Invoices::RegenerateFromVoidedService.call(voided_invoice:, fees_params:) }

      shared_examples "refuses an invoice that is not voided" do
        it "refuses it without creating anything" do
          expect { result }
            .to not_change(Invoice, :count)
            .and not_change(Fee, :count)
            .and not_change(AdjustedFee, :count)
            .and not_change(InvoiceSubscription, :count)

          expect(result).to be_failure
          expect(result.error).to be_a(BaseService::ForbiddenFailure)
          expect(result.error.code).to eq("status_not_voided")
          expect(voided_invoice.reload.status).to eq(original_invoice_status.to_s)
        end
      end

      context "when it is a draft" do
        let(:original_invoice_status) { :draft }

        it_behaves_like "refuses an invoice that is not voided"
      end

      context "when it is finalized" do
        let(:original_invoice_status) { :finalized }

        it_behaves_like "refuses an invoice that is not voided"
      end

      context "when it is failed" do
        let(:original_invoice_status) { :failed }

        it_behaves_like "refuses an invoice that is not voided"
      end

      context "when it is pending" do
        let(:original_invoice_status) { :pending }

        it_behaves_like "refuses an invoice that is not voided"
      end
    end

    context "when the regenerated invoice is voided in turn" do
      let(:first_replacement) do
        replacement = Invoices::RegenerateFromVoidedService.call!(voided_invoice:, fees_params:).invoice
        Invoices::VoidService.call!(invoice: replacement)
        replacement.reload
      end

      it "regenerates the voided replacement" do
        result = Invoices::RegenerateFromVoidedService.call(
          voided_invoice: first_replacement,
          fees_params: [{id: first_replacement.fees.first.id, units: 1}]
        )

        expect(result).to be_success
        expect(result.invoice.voided_invoice_id).to eq(first_replacement.id)
        expect(Invoice.where(voided_invoice_id: voided_invoice.id)).to eq([first_replacement])
      end
    end

    context "with two concurrent regenerations of the same voided invoice", transaction: false do
      it "creates one replacement and refuses the other" do
        voided_invoice_id = voided_invoice.id
        results = regenerate_concurrently(voided_invoice_id, fees_params)

        expect(results.count(&:success?)).to eq(1)
        expect(results.reject(&:success?).map { |r| [r.error.class, r.error.code] })
          .to eq([[BaseService::ForbiddenFailure, "invoice_already_regenerated"]])
        expect(Invoice.where(voided_invoice_id:).count).to eq(1)
      end
    end

    context "with billing entity resolution" do
      it "carries the voided invoice's billing_entity to the regenerated invoice" do
        other_billing_entity = create(:billing_entity, organization:)
        voided_invoice.update!(billing_entity: other_billing_entity)

        expect(regenerate_result.invoice.billing_entity).to eq(other_billing_entity)
      end
    end

    context "with a plan-limited coupon" do
      let(:coupon) do
        create(:coupon, organization:, coupon_type: :percentage, limited_plans: true, percentage_rate: 100)
      end

      before do
        tax
        create(:coupon_plan, coupon:, plan:)
        create(:applied_coupon, coupon:, customer:, percentage_rate: 100)
      end

      it "calculates taxes from the discounted fee amount" do
        invoice = regenerate_result.invoice

        expect(invoice).to have_attributes(
          fees_amount_cents: 50_500,
          coupons_amount_cents: 50_500,
          sub_total_excluding_taxes_amount_cents: 0,
          taxes_amount_cents: 0,
          total_amount_cents: 0,
          payment_status: "succeeded"
        )
      end
    end

    context "with a fee type limited coupon" do
      let(:coupon) do
        create(:coupon, organization:, coupon_type: :percentage, percentage_rate: 100, allowed_fee_types: ["subscription"])
      end

      before do
        tax
        create(:applied_coupon, coupon:, customer:, percentage_rate: 100)
      end

      it "reapplies the coupon to the targeted fee types" do
        invoice = regenerate_result.invoice

        expect(invoice).to have_attributes(
          fees_amount_cents: 50_500,
          coupons_amount_cents: 50_500,
          sub_total_excluding_taxes_amount_cents: 0,
          total_amount_cents: 0
        )
      end

      context "when no fee matches the targeted fee types" do
        let(:coupon) do
          create(:coupon, organization:, coupon_type: :percentage, percentage_rate: 100, allowed_fee_types: ["charge"])
        end

        it "does not discount the regenerated invoice" do
          invoice = regenerate_result.invoice

          expect(invoice).to have_attributes(
            fees_amount_cents: 50_500,
            coupons_amount_cents: 0,
            sub_total_excluding_taxes_amount_cents: 50_500,
            taxes_amount_cents: 10_100, # 50_500 x 20%
            total_amount_cents: 60_600
          )
        end
      end
    end

    context "with a coupon, a credit note and a wallet" do
      let(:fees_params) do
        [{id: original_fee.id, subscription_id: subscription.id, units: 1, unit_amount_cents: 10}]
      end
      let(:applied_coupon) { create(:applied_coupon, customer:, coupon: create(:coupon, organization:), amount_cents: 13, amount_currency: "EUR") }
      let(:credit_note) do
        create(:credit_note, customer:, invoice: create(:invoice, organization:, customer:, invoice_type: :one_off), total_amount_cents: 300, credit_amount_cents: 300, balance_amount_cents: 300)
      end
      let(:wallet) { create(:wallet, :with_inbound_transaction, customer:, balance_cents: 1000, credits_balance: 10) }

      before do
        tax
        applied_coupon
        credit_note
        wallet
      end

      it "applies the coupon before taxes, then the credit note, then the prepaid credits" do
        invoice = regenerate_result.invoice.reload

        expect(invoice).to have_attributes(
          fees_amount_cents: 1000, # 1 unit * 10.00
          coupons_amount_cents: 13,
          sub_total_excluding_taxes_amount_cents: 987, # 1000 - 13
          taxes_amount_cents: 197, # 20 % of 987 = 197.4, rounded
          sub_total_including_taxes_amount_cents: 1184, # 987 + 197
          credit_notes_amount_cents: 300,
          prepaid_credit_amount_cents: 884, # 1184 - 300, what the credit note leaves
          total_amount_cents: 0, # 1184 - 300 - 884
          payment_status: "succeeded",
          status: "finalized"
        )
        expect(applied_coupon.reload.status).to eq("terminated")
        expect(credit_note.reload.balance_amount_cents).to eq(0) # 300 - 300
        expect(wallet.reload.balance_cents).to eq(116) # 1000 - 884
      end
    end

    context "with the payment term" do
      it "inherits the voided invoice's snapshotted term instead of the live customer term" do
        voided_invoice.update!(payment_term: {term_type: "net", days: 60}, net_payment_term: 60)
        customer.update!(payment_term: {term_type: "end_of_month"}, net_payment_term: nil)

        invoice = regenerate_result.invoice
        expect(invoice.payment_term).to eq("term_type" => "net", "days" => 60)
        expect(invoice.net_payment_term).to eq(60)
        expect(invoice.payment_due_date).to eq(invoice.issuing_date + 60.days)
      end

      it "calculates a non-net snapshot from the new issuing date" do
        voided_invoice.update!(payment_term: {term_type: "end_of_month"}, net_payment_term: nil)
        customer.update!(payment_term: {term_type: "net", days: 60}, net_payment_term: 60)

        invoice = regenerate_result.invoice

        expect(invoice.payment_term).to eq("term_type" => "end_of_month")
        expect(invoice.net_payment_term).to be_nil
        expect(invoice.payment_due_date).to eq(invoice.issuing_date.end_of_month)
      end

      it "derives a net term from the integer alias of a pre-feature voided invoice" do
        voided_invoice.update!(payment_term: nil, net_payment_term: 30, payment_term_source: nil)

        invoice = regenerate_result.invoice
        expect(invoice.payment_term).to eq("term_type" => "net", "days" => 30)
        expect(invoice.payment_term_source).to be_nil
        expect(invoice.net_payment_term).to eq(30)
        expect(invoice.payment_due_date).to eq(invoice.issuing_date + 30.days)
      end
    end

    context "with connections" do
      let(:gocardless) { create(:gocardless_customer, customer:, organization:) }
      let(:netsuite) { create(:netsuite_customer, customer:, organization:) }
      let(:stripe) { create(:stripe_customer, customer:, organization:, is_default: true) }

      before do
        organization.enable_feature_flag!(:multi_connection)
        stripe
      end

      context "when the voided invoice has a connection snapshot" do
        before do
          create(:invoice_connection, invoice: voided_invoice, category: :payment, payment_provider_customer: gocardless)
          create(:invoice_connection, invoice: voided_invoice, category: :accounting,
            payment_provider_customer: nil, integration_customer: netsuite)
        end

        it "carries the voided invoice's connections instead of the live routing" do
          expect(regenerate_result.invoice.invoice_connections).to match_array([
            have_attributes(category: "payment", payment_provider_customer_id: gocardless.id, integration_customer_id: nil),
            have_attributes(category: "accounting", payment_provider_customer_id: nil, integration_customer_id: netsuite.id)
          ])
        end

        context "when the snapshotted provider customer was deleted" do
          before { gocardless.discard! }

          it "snapshots no payment connection rather than the customer default" do
            expect(regenerate_result.invoice.invoice_connections).to match_array([
              have_attributes(category: "accounting", payment_provider_customer_id: nil, integration_customer_id: netsuite.id)
            ])
          end
        end
      end

      context "when the voided invoice has no connection snapshot" do
        it "snapshots no connection" do
          expect(regenerate_result.invoice.invoice_connections).to be_empty
        end
      end
    end

    context "with the purchase order number" do
      before { voided_invoice.update!(purchase_order_number: "PO-ORIGINAL") }

      context "when no purchase_order_number is provided" do
        it "inherits the value from the voided invoice" do
          expect(regenerate_result.invoice.purchase_order_number).to eq("PO-ORIGINAL")
        end

        it "writes the inherited value to the search terms" do
          invoice = regenerate_result.invoice.reload

          expect(invoice.search_terms).to include("PO-ORIGINAL")
          expect(invoice.search_terms).to include(invoice.number)
        end
      end

      context "when a purchase_order_number is provided" do
        it "stores the normalized provided value on the regenerated invoice" do
          result = Invoices::RegenerateFromVoidedService.call!(
            voided_invoice:, fees_params:, purchase_order_number: "  PO-EDITED  "
          )

          expect(result.invoice.purchase_order_number).to eq("PO-EDITED")
        end

        it "writes the provided value to the search terms" do
          result = Invoices::RegenerateFromVoidedService.call!(
            voided_invoice:, fees_params:, purchase_order_number: "  PO-EDITED  "
          )

          expect(result.invoice.reload.search_terms).to include("PO-EDITED")
        end
      end

      context "when a blank purchase_order_number is provided" do
        it "clears the value on the regenerated invoice" do
          result = Invoices::RegenerateFromVoidedService.call!(
            voided_invoice:, fees_params:, purchase_order_number: "   "
          )

          expect(result.invoice.purchase_order_number).to be_nil
        end

        it "keeps the voided invoice value out of the search terms" do
          result = Invoices::RegenerateFromVoidedService.call!(
            voided_invoice:, fees_params:, purchase_order_number: "   "
          )

          expect(result.invoice.reload.search_terms).not_to include("PO-ORIGINAL")
        end
      end

      context "when the regenerated invoice is closed instead of finalized" do
        let(:fees_params) do
          [
            {
              id: original_fee.id,
              subscription_id: subscription.id,
              units: 10,
              unit_amount_cents: 0
            }
          ]
        end

        before { customer.update!(finalize_zero_amount_invoice: :skip) }

        it "writes the purchase order number to the search terms" do
          invoice = regenerate_result.invoice.reload

          expect(invoice).to be_closed
          expect(invoice.search_terms).to include("PO-ORIGINAL")
        end
      end
    end

    context "when voided fee has pay_in_advance_event_transaction_id" do
      before do
        original_fee.update!(pay_in_advance_event_transaction_id: "txn_123", pay_in_advance: true)
      end

      it "duplicates pay_in_advance_event_transaction_id and sets original_fee_id" do
        regenerated_fee = regenerate_result.invoice.fees.first

        expect(regenerated_fee.pay_in_advance_event_transaction_id).to eq("txn_123")
        expect(regenerated_fee.original_fee_id).to eq(original_fee.id)
        expect(original_fee.reload.pay_in_advance_event_transaction_id).to eq("txn_123")
      end
    end

    context "when the voided fee carries a progressive billing credit" do
      let(:charge) { create(:standard_charge, plan:, organization:) }
      let(:original_invoice) do
        create(:invoice, :subscription, :voided, customer:, organization:, currency: "EUR", subscriptions: [subscription]).tap do |invoice|
          invoice.invoice_subscriptions.sole.update!(
            charges_from_datetime: DateTime.new(2023, 2, 1),
            charges_to_datetime: DateTime.new(2023, 3, 1),
            timestamp: DateTime.new(2023, 3, 1)
          )
        end
      end
      let(:original_fee) do
        create(
          :charge_fee,
          invoice: original_invoice,
          subscription:,
          charge:,
          units: 10,
          amount_cents: 1000,
          unit_amount_cents: 100,
          precise_coupons_amount_cents: 200,
          progressive_billing_credit_amount_cents: 200
        )
      end
      let(:progressive_billing_invoice) do
        create(
          :invoice,
          :progressive_billing_invoice,
          customer:,
          organization:,
          currency: "EUR",
          status: :finalized,
          fees_amount_cents: 300,
          issuing_date: Date.new(2023, 2, 15),
          subscriptions: [subscription]
        ).tap do |invoice|
          invoice.invoice_subscriptions.sole.update!(
            charges_from_datetime: DateTime.new(2023, 2, 1),
            charges_to_datetime: DateTime.new(2023, 3, 1),
            timestamp: DateTime.new(2023, 2, 15)
          )
        end
      end
      let(:fees_params) do
        [{id: original_fee.id, subscription_id: subscription.id, units: 10, unit_amount_cents: 100}]
      end

      before do
        create(:charge_fee, invoice: progressive_billing_invoice, subscription:, charge:, amount_cents: 300)
      end

      it "stores only the recomputed progressive billing credit on the regenerated fee" do
        regenerated_invoice = regenerate_result.invoice
        regenerated_fee = regenerated_invoice.fees.sole

        # min(300 to invoice from the progressive billing invoice, 300 creditable on its fee, 1000 fee amount),
        # not 200 copied from the voided fee, nor 200 copied + 300 recomputed
        expect(regenerated_fee.progressive_billing_credit_amount_cents).to eq(300)
        expect(regenerated_fee.precise_coupons_amount_cents).to eq(300)
        expect(regenerated_invoice.progressive_billing_credit_amount_cents).to eq(300)
        expect(regenerated_invoice.fees.sum(:progressive_billing_credit_amount_cents))
          .to eq(regenerated_invoice.progressive_billing_credit_amount_cents)
        expect(original_fee.reload.progressive_billing_credit_amount_cents).to eq(200)
      end

      context "with a coupon larger than what the progressive billing credit leaves" do
        let(:fees_params) do
          [{id: original_fee.id, subscription_id: subscription.id, units: 10, unit_amount_cents: 1}]
        end
        let(:applied_coupon) { create(:applied_coupon, customer:, coupon: create(:coupon, organization:), amount_cents: 900, amount_currency: "EUR") }

        before { applied_coupon }

        it "caps the coupon at what the progressive billing credit leaves" do
          invoice = regenerate_result.invoice.reload

          expect(invoice).to have_attributes(
            fees_amount_cents: 1000, # 10 units * 1.00
            progressive_billing_credit_amount_cents: 300,
            coupons_amount_cents: 700, # 1000 - 300, less than the coupon of 900
            sub_total_excluding_taxes_amount_cents: 0, # 1000 - 300 - 700
            total_amount_cents: 0,
            payment_status: "succeeded"
          )
          expect(invoice.fees.sole).to have_attributes(
            progressive_billing_credit_amount_cents: 300,
            precise_coupons_amount_cents: 1000 # 300 progressive billing credit + 700 coupon
          )
          expect(applied_coupon.reload.status).to eq("active") # 200 left of 900
        end
      end

      context "with a coupon smaller than what the progressive billing credit leaves" do
        let(:fees_params) do
          [{id: original_fee.id, subscription_id: subscription.id, units: 10, unit_amount_cents: 1}]
        end
        let(:applied_coupon) { create(:applied_coupon, customer:, coupon: create(:coupon, organization:), amount_cents: 250, amount_currency: "EUR") }

        before do
          tax
          applied_coupon
        end

        it "adds the coupon to the progressive billing credit and taxes what is left" do
          invoice = regenerate_result.invoice.reload

          expect(invoice).to have_attributes(
            fees_amount_cents: 1000, # 10 units * 1.00
            progressive_billing_credit_amount_cents: 300,
            coupons_amount_cents: 250,
            sub_total_excluding_taxes_amount_cents: 450, # 1000 - 300 - 250
            taxes_amount_cents: 90, # 20 % of 450
            total_amount_cents: 540, # 450 + 90
            payment_status: "pending"
          )
          expect(invoice.fees.sole).to have_attributes(
            progressive_billing_credit_amount_cents: 300,
            precise_coupons_amount_cents: 550, # 300 progressive billing credit + 250 * (1000 - 300) / 700 coupon
            taxes_amount_cents: 90 # 20 % of (1000 - 550)
          )
          expect(applied_coupon.reload.status).to eq("terminated")
        end
      end
    end

    describe "invoice_subscriptions duplication" do
      context "when voided invoice is subscription type" do
        it "duplicates invoice_subscriptions to the regenerated invoice" do
          regenerated_invoice = regenerate_result.invoice

          expect(regenerated_invoice.invoice_subscriptions).not_to be_empty
          expect(regenerated_invoice.invoice_subscriptions.count).to eq(voided_invoice.invoice_subscriptions.count)
        end

        context "when the voided invoice was already regenerated" do
          subject(:result) { Invoices::RegenerateFromVoidedService.call(voided_invoice:, fees_params:) }

          let(:first_replacement) { Invoices::RegenerateFromVoidedService.call!(voided_invoice:, fees_params:).invoice }

          before { first_replacement }

          it "refuses a second replacement without adding anything" do
            expect { result }
              .to not_change(Invoice, :count)
              .and not_change(Fee, :count)
              .and not_change(AdjustedFee, :count)
              .and not_change(InvoiceSubscription, :count)

            expect(result).to be_failure
            expect(result.error).to be_a(BaseService::ForbiddenFailure)
            expect(result.error.code).to eq("invoice_already_regenerated")
            expect(Invoice.where(voided_invoice_id: voided_invoice.id)).to eq([first_replacement])
          end

          context "when the first replacement is still pending" do
            before { first_replacement.update!(status: :pending, tax_status: :pending) }

            it "refuses a second replacement" do
              expect(result).to be_failure
              expect(result.error).to be_a(BaseService::ForbiddenFailure)
              expect(result.error.code).to eq("invoice_already_regenerated")
              expect(Invoice.where(voided_invoice_id: voided_invoice.id)).to eq([first_replacement])
            end
          end
        end

        context "when an invoice of another organization points at the voided invoice" do
          before { create(:invoice, organization: create(:organization), voided_invoice_id: voided_invoice.id) }

          it "regenerates the invoice" do
            expect(regenerate_result).to be_success
            expect(regenerate_result.invoice.voided_invoice_id).to eq(voided_invoice.id)
          end
        end
      end

      context "when voided invoice is progressive_billing type" do
        let(:voided_invoice) do
          create(
            :invoice,
            :progressive_billing_invoice,
            :voided,
            customer:,
            organization:,
            currency: "EUR",
            subscriptions: [subscription]
          )
        end
        let(:original_fee) do
          create(:charge_fee, invoice: voided_invoice, subscription:, amount_cents: 1000, unit_amount_cents: 1000)
        end
        let(:second_usage_threshold) { create(:usage_threshold, plan:, amount_cents: 2000) }
        let(:second_applied_usage_threshold) do
          create(
            :applied_usage_threshold,
            invoice: voided_invoice,
            usage_threshold: second_usage_threshold,
            organization:,
            lifetime_usage_amount_cents: 2000
          )
        end

        before do
          second_applied_usage_threshold
        end

        it "duplicates invoice_subscriptions to the regenerated invoice" do
          regenerated_invoice = regenerate_result.invoice

          expect(regenerated_invoice.invoice_subscriptions).not_to be_empty
          expect(regenerated_invoice.invoice_subscriptions.count).to eq(voided_invoice.invoice_subscriptions.count)
        end

        it "duplicates applied_usage_thresholds to the regenerated invoice" do
          regenerated_invoice = regenerate_result.invoice

          expect(voided_invoice.applied_usage_thresholds.count).to eq(2)
          expect(regenerated_invoice.applied_usage_thresholds.count).to eq(2)
          expect(regenerated_invoice.applied_usage_thresholds.pluck(:usage_threshold_id, :lifetime_usage_amount_cents))
            .to match_array(voided_invoice.applied_usage_thresholds.pluck(:usage_threshold_id, :lifetime_usage_amount_cents))
          expect(regenerated_invoice.applied_usage_thresholds.pluck(:id))
            .not_to match_array(voided_invoice.applied_usage_thresholds.pluck(:id))
        end

        it "keeps the progressive billing trigger" do
          expect(regenerate_result.invoice.progressive_billing_trigger).to eq("usage_threshold")
        end

        context "when another progressive billing invoice of the subscription holds its lock" do
          before { stub_const("Subscriptions::LockService::ACQUIRE_LOCK_TIMEOUT", 0) }

          it "fails to acquire the lock and regenerates nothing" do
            with_advisory_lock("subscription-#{subscription.id}", lock_released_after: 2.seconds) do
              result = Invoices::RegenerateFromVoidedService.call(voided_invoice:, fees_params:)

              expect(result.error).to be_a(BaseService::LockAcquisitionFailure)
            end

            expect(Invoice.where(voided_invoice_id: voided_invoice.id)).to be_empty
          end
        end

        context "when the voided invoice was already regenerated" do
          subject(:result) { Invoices::RegenerateFromVoidedService.call(voided_invoice:, fees_params:) }

          let(:first_replacement) { Invoices::RegenerateFromVoidedService.call!(voided_invoice:, fees_params:).invoice }

          before { first_replacement }

          it "refuses a second replacement without adding anything" do
            expect { result }
              .to not_change(Invoice, :count)
              .and not_change(Fee, :count)
              .and not_change(AdjustedFee, :count)
              .and not_change(InvoiceSubscription, :count)

            expect(result).to be_failure
            expect(result.error).to be_a(BaseService::ForbiddenFailure)
            expect(result.error.code).to eq("invoice_already_regenerated")
            expect(Invoice.where(voided_invoice_id: voided_invoice.id)).to eq([first_replacement])
          end
        end

        context "with two concurrent regenerations of the same voided invoice", transaction: false do
          # Without a wait on the subscription lock, a second request that reached it while the
          # first one holds it would answer a lock failure instead of the refusal.
          before { stub_const("Subscriptions::LockService::ACQUIRE_LOCK_TIMEOUT", 0) }

          it "waits on the invoice row lock and refuses the second one" do
            voided_invoice_id = voided_invoice.id
            results = regenerate_concurrently(voided_invoice_id, fees_params)

            expect(results.first).to be_success
            expect([results.last.error.class, results.last.error.code])
              .to eq([BaseService::ForbiddenFailure, "invoice_already_regenerated"])
            expect(Invoice.where(voided_invoice_id:).count).to eq(1)
          end
        end

        context "when the voided invoice was triggered by a wallet expiration" do
          let(:wallet) { create(:wallet, customer:) }

          before do
            voided_invoice.update!(progressive_billing_trigger: "wallet_expiration")
            create(:applied_wallet_expiration, invoice: voided_invoice, wallet:, organization:)
          end

          it "duplicates the applied wallet expiration to the regenerated invoice" do
            regenerated_invoice = regenerate_result.invoice

            expect(regenerated_invoice.progressive_billing_trigger).to eq("wallet_expiration")
            expect(regenerated_invoice.applied_wallet_expiration.wallet).to eq(wallet)
            expect(voided_invoice.reload.applied_wallet_expiration.wallet).to eq(wallet)
          end
        end
      end

      context "when voided invoice is one_off type" do
        let(:add_on) { create(:add_on, organization:) }
        let(:voided_invoice) do
          create(:invoice, :voided, invoice_type: :one_off, customer:, organization:, currency: "EUR")
        end
        let(:original_fee) do
          create(:one_off_fee, invoice: voided_invoice, add_on:, subscription:, amount_cents: 1000, unit_amount_cents: 1000)
        end
        let(:fees_params) do
          [{id: original_fee.id, units: 2, unit_amount_cents: 1000}]
        end

        it "does not create invoice_subscriptions on the regenerated invoice" do
          expect(regenerate_result.invoice.invoice_subscriptions).to be_empty
        end

        context "when the voided invoice was already regenerated" do
          before { Invoices::RegenerateFromVoidedService.call!(voided_invoice:, fees_params:) }

          it "refuses a second replacement" do
            result = Invoices::RegenerateFromVoidedService.call(voided_invoice:, fees_params:)

            expect(result).to be_failure
            expect(result.error).to be_a(BaseService::ForbiddenFailure)
            expect(result.error.code).to eq("invoice_already_regenerated")
            expect(Invoice.where(voided_invoice_id: voided_invoice.id).count).to eq(1)
          end
        end
      end

      context "when voided invoice is credit type" do
        let(:voided_invoice) do
          create(:invoice, :credit, :voided, customer:, organization:, currency: "EUR")
        end
        let(:original_fee) do
          create(:fee, invoice: voided_invoice, amount_cents: 1000, unit_amount_cents: 1000, fee_type: :credit)
        end
        let(:fees_params) do
          [{id: original_fee.id, units: 2, unit_amount_cents: 1000}]
        end

        it "does not create invoice_subscriptions on the regenerated invoice" do
          expect(regenerate_result.invoice.invoice_subscriptions).to be_empty
        end
      end
    end

    describe "issuing_date and payment_due_date" do
      let(:regeneration_date) { DateTime.new(2023, 3, 10) }
      let(:subscription_invoice_issuing_date_anchor) { "next_period_start" }

      let(:customer) do
        create(
          :customer,
          organization:,
          invoice_grace_period: 30,
          payment_term: {term_type: "net", days: 30},
          net_payment_term: 30,
          subscription_invoice_issuing_date_anchor:,
          subscription_invoice_issuing_date_adjustment:
        )
      end

      let(:voided_invoice) do
        original_invoice
        travel_to(DateTime.new(2023, 2, 1)) { perform_billing }
        subscription.invoices.order(:created_at).last.tap { |invoice| invoice.update!(status: :voided) }
      end

      let(:fees_params) do
        voided_invoice.fees.map { |fee| {id: fee.id, subscription_id: fee.subscription_id, units: fee.units} }
      end

      before { voided_invoice }

      shared_examples "an invoice issued at the regeneration date" do
        it "ignores the voided invoice dates and the grace period" do
          expect(voided_invoice.issuing_date).to eq(voided_issuing_date)

          travel_to(regeneration_date) do
            invoice = regenerate_result.invoice

            expect(invoice.issuing_date).to eq(regeneration_date.to_date)
            expect(invoice.payment_due_date).to eq(regeneration_date.to_date + 30.days)
          end
        end
      end

      context "when aligning the issuing date with the finalization date" do
        let(:subscription_invoice_issuing_date_adjustment) { "align_with_finalization_date" }
        let(:voided_issuing_date) { Date.new(2023, 3, 3) }

        it_behaves_like "an invoice issued at the regeneration date"
      end

      context "when keeping the anchor" do
        let(:subscription_invoice_issuing_date_adjustment) { "keep_anchor" }

        context "with the next_period_start anchor" do
          let(:subscription_invoice_issuing_date_anchor) { "next_period_start" }
          let(:voided_issuing_date) { Date.new(2023, 2, 1) }

          it_behaves_like "an invoice issued at the regeneration date"
        end

        context "with the current_period_end anchor" do
          let(:subscription_invoice_issuing_date_anchor) { "current_period_end" }
          let(:voided_issuing_date) { Date.new(2023, 1, 31) }

          it_behaves_like "an invoice issued at the regeneration date"
        end
      end
    end

    it "creates a payment" do
      allow(Invoices::Payments::CreateService).to receive(:call_async)

      regenerate_result

      expect(Invoices::Payments::CreateService).to have_received(:call_async).once
    end

    it "enqueues a SendWebhookJob for the invoice" do
      expect do
        regenerate_result
      end.to have_enqueued_job(SendWebhookJob).with("invoice.created", Invoice)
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
      let(:publish_call) { Invoices::RegenerateFromVoidedService.call!(voided_invoice:, fees_params:) }
    end

    context "when the customer skips zero amount invoices and the regenerated invoice is worth zero" do
      let(:fees_params) do
        [{id: original_fee.id, subscription_id: subscription.id, units: 10, unit_amount_cents: 0}]
      end

      before do
        customer.update!(finalize_zero_amount_invoice: :skip)
        allow(Invoices::Payments::CreateService).to receive(:call_async)
      end

      it "closes the invoice, enqueues no webhook and no documents job, and requests no payment" do
        result = regenerate_result

        expect(result.invoice).to be_closed
        expect(SendWebhookJob).not_to have_been_enqueued.with("invoice.created", Invoice)
        expect(Invoices::GenerateDocumentsJob).not_to have_been_enqueued
        expect(Invoices::Payments::CreateService).not_to have_received(:call_async)
      end
    end

    it "produces an activity log" do
      invoice = regenerate_result.invoice

      expect(Utils::ActivityLog).to have_produced("invoice.created").with(invoice)
    end

    it "enqueues GenerateDocumentsJob with email false" do
      expect do
        regenerate_result
      end.to have_enqueued_job(Invoices::GenerateDocumentsJob).with(hash_including(notify: false))
    end

    context "with lago_premium", :premium do
      it "enqueues GenerateDocumentsJob with email true" do
        expect do
          regenerate_result
        end.to have_enqueued_job(Invoices::GenerateDocumentsJob).with(hash_including(notify: true))
      end

      context "when organization does not have right email settings" do
        before { customer.billing_entity.update!(email_settings: []) }

        it "enqueues GenerateDocumentsJob with email false" do
          expect do
            regenerate_result
          end.to have_enqueued_job(Invoices::GenerateDocumentsJob).with(hash_including(notify: false))
        end
      end
    end

    it_behaves_like "syncs invoice" do
      let(:service_call) { regenerate_result }
    end

    describe "presentation_breakdowns handling" do
      before do
        create(:presentation_breakdown, fee: original_fee, presentation_by: {"department" => "eng"}, units: 6)
        create(:presentation_breakdown, fee: original_fee, presentation_by: {"department" => "sales"}, units: 4)
      end

      context "when adjusting units" do
        let(:fees_params) do
          [
            {
              id: original_fee.id,
              subscription_id: subscription.id,
              units: 3
            }
          ]
        end

        it "regenerates the fee without presentation_breakdowns" do
          regenerated_fee = regenerate_result.invoice.fees.first

          expect(regenerated_fee.presentation_breakdowns).to be_empty
        end
      end

      context "when adjusting unit amount but keeping units" do
        let(:fees_params) do
          [
            {
              id: original_fee.id,
              subscription_id: subscription.id,
              units: original_fee.units,
              unit_amount_cents: 99.99
            }
          ]
        end

        it "preserves the breakdowns on the regenerated fee" do
          regenerated_fee = regenerate_result.invoice.fees.first

          expect(regenerated_fee.presentation_breakdowns.map { |b| b.units.to_f })
            .to match_array([6.0, 4.0])
        end
      end

      context "when adjusting display name only" do
        let(:fees_params) do
          [
            {
              id: original_fee.id,
              subscription_id: subscription.id,
              invoice_display_name: "renamed",
              units: original_fee.units
            }
          ]
        end

        it "preserves the breakdowns on the regenerated fee" do
          regenerated_fee = regenerate_result.invoice.fees.first

          expect(regenerated_fee.invoice_display_name).to eq("renamed")
          expect(regenerated_fee.presentation_breakdowns.map(&:presentation_by))
            .to match_array([{"department" => "eng"}, {"department" => "sales"}])
        end
      end

      context "when the voided fee is a fixed_charge fee with adjusted units" do
        let(:fixed_charge) { create(:fixed_charge, plan:, charge_model: "standard", properties: {amount: "10"}) }

        let(:original_invoice) do
          travel_to(DateTime.new(2023, 1, 15)) { perform_billing }
          invoice = subscription.invoices.first

          create(
            :fixed_charge_fee,
            invoice:,
            subscription:,
            fixed_charge:,
            amount_cents: 5000,
            precise_amount_cents: 5000.0,
            units: 5,
            unit_amount_cents: 1000,
            precise_unit_amount: 10,
            properties: {
              fixed_charges_from_datetime: subscription.started_at.beginning_of_day,
              fixed_charges_to_datetime: subscription.started_at.end_of_month.end_of_day
            }
          )

          invoice.update!(status: :voided)
          invoice
        end

        let(:fixed_charge_fee) { original_invoice.fees.find_by(fee_type: :fixed_charge) }
        let(:fees_params) do
          [
            {
              id: fixed_charge_fee.id,
              subscription_id: subscription.id,
              units: 9
            }
          ]
        end

        before do
          create(:presentation_breakdown, fee: fixed_charge_fee, presentation_by: {"region" => "eu"}, units: 3)
          create(:presentation_breakdown, fee: fixed_charge_fee, presentation_by: {"region" => "us"}, units: 2)
        end

        it "regenerates the fixed-charge fee without presentation_breakdowns" do
          regenerated_fee = regenerate_result.invoice.fees.find_by(fixed_charge_id: fixed_charge.id)

          expect(regenerated_fee.units).to eq(9)
          expect(regenerated_fee.presentation_breakdowns).to be_empty
        end
      end

      context "when only invoice_display_name changed" do
        let(:fees_params) do
          [
            {
              id: original_fee.id,
              subscription_id: subscription.id,
              invoice_display_name: "renamed"
            }
          ]
        end

        it "does not preserve stale breakdowns on the regenerated fee" do
          regenerated_fee = regenerate_result.invoice.fees.first

          expect(regenerated_fee.units).not_to eq(original_fee.units)
          expect(regenerated_fee.presentation_breakdowns).to be_empty
        end
      end
    end

    context "when clearing a previously set invoice_display_name" do
      let(:fees_params) do
        [
          {
            id: original_fee.id,
            subscription_id: subscription.id,
            invoice_display_name: nil
          }
        ]
      end

      before { original_fee.update!(invoice_display_name: "old-custom-name") }

      it "clears the display name instead of keeping the previous one" do
        regenerated_fee = regenerate_result.invoice.fees.first

        expect(regenerated_fee.invoice_display_name).to be_nil
      end
    end

    context "when invoice_display_name is omitted and the fee already has a custom name" do
      let(:fees_params) do
        [
          {
            id: original_fee.id,
            subscription_id: subscription.id,
            units: original_fee.units
          }
        ]
      end

      before { original_fee.update!(invoice_display_name: "old-custom-name") }

      it "keeps the existing display name instead of clearing it" do
        regenerated_fee = regenerate_result.invoice.fees.first

        expect(regenerated_fee.invoice_display_name).to eq("old-custom-name")
      end
    end

    context "with updated units" do
      let(:fees_params) do
        [
          {
            id: original_fee.id,
            subscription_id: subscription.id,
            units: 3
          }
        ]
      end

      it "regenerates invoice" do
        regenerated_fee = regenerate_result.invoice.fees.first

        expect(regenerated_fee.invoice_display_name).to eq nil
        expect(regenerated_fee.units).to eq 3
        expect(regenerated_fee.unit_amount_cents).to eq original_fee.unit_amount_cents
        expect(regenerated_fee.amount_cents).to eq 3 * original_fee.unit_amount_cents
      end
    end

    context "with updated units on a plan amount with no exact Float representation" do
      let(:plan) { create(:plan, organization:, amount_cents: 9032, pay_in_advance: true) }
      let(:fees_params) do
        [
          {
            id: original_fee.id,
            subscription_id: subscription.id,
            units: 3
          }
        ]
      end

      it "regenerates the fee with the exact unit amount" do
        regenerated_fee = regenerate_result.invoice.fees.first

        expect(regenerated_fee.reload).to have_attributes(
          units: 3,
          amount_cents: 27_096, # 3 units * 9032 cents
          unit_amount_cents: 9032,
          precise_unit_amount: BigDecimal("90.32") # 9032 cents / 100
        )
      end
    end

    context "when a plan charge was soft deleted" do
      let(:parent_charge) { create(:standard_charge, plan:, organization:) }
      let(:charge) do
        create(
          :graduated_charge,
          plan:,
          organization:,
          parent: parent_charge,
          code: "client_files_count_2",
          invoice_display_name: "Active files",
          properties: {
            graduated_ranges: [
              {from_value: 0, to_value: 1, flat_amount: "0", per_unit_amount: "0"},
              {from_value: 2, to_value: nil, flat_amount: "0", per_unit_amount: "2.37"}
            ]
          }
        )
      end

      let(:original_invoice) do
        travel_to(DateTime.new(2023, 1, 15)) { perform_billing }
        invoice = subscription.invoices.first

        invoice.update!(status: :voided)
        invoice
      end

      let(:fees_params) do
        [
          {
            id: original_fee.id,
            subscription_id: subscription.id,
            units: original_fee.units
          },
          {
            charge_id: charge.id,
            subscription_id: subscription.id,
            units: 2
          }
        ]
      end

      before do
        original_invoice
        charge.discard!
      end

      it "raises a not found error" do
        expect { regenerate_result }.to raise_error(BaseService::NotFoundFailure, "charge_not_found")
      end
    end

    context "with fixed charge fees" do
      let(:fixed_charge) do
        create(
          :fixed_charge,
          plan:,
          charge_model: "standard",
          properties: {amount: "10"}
        )
      end

      let(:original_invoice) do
        travel_to(DateTime.new(2023, 1, 15)) { perform_billing }
        invoice = subscription.invoices.first

        # Add a fixed charge fee to the invoice
        create(
          :fixed_charge_fee,
          invoice:,
          subscription:,
          fixed_charge:,
          amount_cents: 5000,
          precise_amount_cents: 5000.0,
          units: 5,
          unit_amount_cents: 1000,
          precise_unit_amount: 10,
          properties: {
            fixed_charges_from_datetime: subscription.started_at.beginning_of_day,
            fixed_charges_to_datetime: subscription.started_at.end_of_month.end_of_day
          }
        )

        invoice.update!(status: :voided)
        invoice
      end

      let(:fixed_charge_fee) { original_invoice.fees.find_by(fee_type: :fixed_charge) }

      context "when adjusting only display name" do
        let(:fees_params) do
          [
            {
              id: fixed_charge_fee.id,
              subscription_id: subscription.id,
              invoice_display_name: "Custom Fixed Charge Name",
              units: 5
            }
          ]
        end

        it "regenerates invoice with adjusted display name" do
          regenerated_fee = regenerate_result.invoice.fees.find_by(fixed_charge_id: fixed_charge.id)

          expect(regenerated_fee.invoice_display_name).to eq "Custom Fixed Charge Name"
          expect(regenerated_fee.units).to eq 5
          expect(regenerated_fee.unit_amount_cents).to eq 1000
          expect(regenerated_fee.amount_cents).to eq 5000
        end
      end

      context "when adjusting units" do
        let(:fees_params) do
          [
            {
              id: fixed_charge_fee.id,
              subscription_id: subscription.id,
              units: 10
            }
          ]
        end

        it "regenerates invoice with adjusted units" do
          regenerated_fee = regenerate_result.invoice.fees.find_by(fixed_charge_id: fixed_charge.id)

          expect(regenerated_fee.units).to eq 10
          expect(regenerated_fee.unit_amount_cents).to eq 1000
          expect(regenerated_fee.amount_cents).to eq 10_000
          expect(regenerated_fee.precise_amount_cents).to eq 10_000.0
        end
      end

      context "when adjusting unit amount" do
        let(:fees_params) do
          [
            {
              id: fixed_charge_fee.id,
              subscription_id: subscription.id,
              units: 5,
              unit_amount_cents: 15.50
            }
          ]
        end

        it "regenerates invoice with adjusted unit amount" do
          regenerated_fee = regenerate_result.invoice.fees.find_by(fixed_charge_id: fixed_charge.id)

          expect(regenerated_fee.units).to eq 5
          expect(regenerated_fee.unit_amount_cents).to eq 1550
          expect(regenerated_fee.amount_cents).to eq 7750
          expect(regenerated_fee.precise_amount_cents).to eq 7750.0
          expect(regenerated_fee.precise_unit_amount).to eq 15.50
        end
      end

      context "when adjusting both units and unit amount" do
        let(:fees_params) do
          [
            {
              id: fixed_charge_fee.id,
              subscription_id: subscription.id,
              invoice_display_name: "Adjusted Fixed Charge",
              units: 8,
              unit_amount_cents: 12.75
            }
          ]
        end

        it "regenerates invoice with all adjustments" do
          regenerated_fee = regenerate_result.invoice.fees.find_by(fixed_charge_id: fixed_charge.id)

          expect(regenerated_fee.invoice_display_name).to eq "Adjusted Fixed Charge"
          expect(regenerated_fee.units).to eq 8
          expect(regenerated_fee.unit_amount_cents).to eq 1275
          expect(regenerated_fee.amount_cents).to eq 10_200
          expect(regenerated_fee.precise_amount_cents).to eq 10_200.0
          expect(regenerated_fee.precise_unit_amount).to eq 12.75
        end
      end

      context "with graduated fixed charge" do
        let(:fixed_charge) do
          create(
            :fixed_charge,
            plan:,
            charge_model: "graduated",
            properties: {
              graduated_ranges: [
                {
                  from_value: 0,
                  to_value: 10,
                  per_unit_amount: "1",
                  flat_amount: "5"
                },
                {
                  from_value: 11,
                  to_value: nil,
                  per_unit_amount: "0.5",
                  flat_amount: "10"
                }
              ]
            }
          )
        end

        let(:original_invoice) do
          travel_to(DateTime.new(2023, 1, 15)) { perform_billing }
          invoice = subscription.invoices.first

          # Add a graduated fixed charge fee
          create(
            :fixed_charge_fee,
            invoice:,
            subscription:,
            fixed_charge:,
            amount_cents: 1500,
            precise_amount_cents: 1500.0,
            units: 10,
            unit_amount_cents: 150,
            precise_unit_amount: 1.5,
            amount_details: {
              "graduated_ranges" => [
                {
                  "from_value" => 0,
                  "to_value" => 10,
                  "per_unit_amount" => "1",
                  "flat_amount" => "5",
                  "per_unit_total_amount" => "10",
                  "total_with_flat_amount" => "15",
                  "units" => "10"
                }
              ]
            },
            properties: {
              fixed_charges_from_datetime: subscription.started_at.beginning_of_day,
              fixed_charges_to_datetime: subscription.started_at.end_of_month.end_of_day
            }
          )

          invoice.update!(status: :voided)
          invoice
        end

        context "when adjusting units" do
          let(:fees_params) do
            [
              {
                id: fixed_charge_fee.id,
                subscription_id: subscription.id,
                units: 15
              }
            ]
          end

          it "regenerates invoice applying graduated model to new units" do
            regenerated_fee = regenerate_result.invoice.fees.find_by(fixed_charge_id: fixed_charge.id)

            # Expected: 5 + (10 * 1) + 10 + (5 * 0.5) = 27.50
            expect(regenerated_fee.units).to eq 15
            expect(regenerated_fee.amount_cents).to eq 2750
            expect(regenerated_fee.precise_amount_cents).to eq 2750.0

            expect(regenerated_fee.amount_details).to be_present
            expect(regenerated_fee.amount_details).to eq(
              {
                "graduated_ranges" => [
                  {
                    "from_value" => 0,
                    "to_value" => 10,
                    "flat_unit_amount" => "5.0",
                    "per_unit_amount" => "1.0",
                    "per_unit_total_amount" => "10.0",
                    "total_with_flat_amount" => "15.0",
                    "units" => "10.0"
                  },
                  {
                    "from_value" => 11,
                    "to_value" => nil,
                    "flat_unit_amount" => "10.0",
                    "per_unit_amount" => "0.5",
                    "per_unit_total_amount" => "2.5",
                    "total_with_flat_amount" => "12.5",
                    "units" => "5.0"
                  }
                ]
              }
            )
          end
        end

        context "when adjusting unit amount" do
          let(:fees_params) do
            [
              {
                id: fixed_charge_fee.id,
                subscription_id: subscription.id,
                units: 10,
                unit_amount_cents: 3.00
              }
            ]
          end

          it "regenerates invoice with adjusted unit amount (not charge model)" do
            regenerated_fee = regenerate_result.invoice.fees.find_by(fixed_charge_id: fixed_charge.id)

            # Expected: 10 units * 3.00 = 30.00 (ignores graduated model)
            expect(regenerated_fee.units).to eq 10
            expect(regenerated_fee.unit_amount_cents).to eq 300
            expect(regenerated_fee.amount_cents).to eq 3000
            expect(regenerated_fee.precise_amount_cents).to eq 3000.0
            expect(regenerated_fee.precise_unit_amount).to eq 3.0
          end
        end
      end

      context "with volume fixed charge" do
        let(:fixed_charge) do
          create(
            :fixed_charge,
            plan:,
            charge_model: "volume",
            properties: {
              volume_ranges: [
                {
                  from_value: 0,
                  to_value: 10,
                  per_unit_amount: "2",
                  flat_amount: "5"
                },
                {
                  from_value: 11,
                  to_value: nil,
                  per_unit_amount: "1.5",
                  flat_amount: "15"
                }
              ]
            }
          )
        end

        let(:original_invoice) do
          travel_to(DateTime.new(2023, 1, 15)) { perform_billing }
          invoice = subscription.invoices.first

          # Add a volume fixed charge fee
          create(
            :fixed_charge_fee,
            invoice:,
            subscription:,
            fixed_charge:,
            amount_cents: 2500,
            precise_amount_cents: 2500.0,
            units: 10,
            unit_amount_cents: 250,
            precise_unit_amount: 2.5,
            amount_details: {
              "volume_ranges" => [
                {
                  "from_value" => 0,
                  "to_value" => 10,
                  "per_unit_amount" => "2",
                  "flat_amount" => "5",
                  "per_unit_total_amount" => "20",
                  "total_with_flat_amount" => "25",
                  "units" => "10"
                }
              ]
            },
            properties: {
              fixed_charges_from_datetime: subscription.started_at.beginning_of_day,
              fixed_charges_to_datetime: subscription.started_at.end_of_month.end_of_day
            }
          )

          invoice.update!(status: :voided)
          invoice
        end

        context "when adjusting units" do
          let(:fees_params) do
            [
              {
                id: fixed_charge_fee.id,
                subscription_id: subscription.id,
                units: 12
              }
            ]
          end

          it "regenerates invoice applying volume model to new units" do
            regenerated_fee = regenerate_result.invoice.fees.find_by(fixed_charge_id: fixed_charge.id)

            # Expected: 15 + (12 * 1.5) = 33.00 (uses second range)
            expect(regenerated_fee.units).to eq 12
            expect(regenerated_fee.amount_cents).to eq 3300
            expect(regenerated_fee.precise_amount_cents).to eq 3300.0

            expect(regenerated_fee.amount_details).to be_present
            expect(regenerated_fee.amount_details).to eq(
              {
                "flat_unit_amount" => "15.0",
                "per_unit_amount" => "1.5",
                "per_unit_total_amount" => "18.0"
              }
            )
          end
        end
      end
    end

    context "when the voided subscription fee is prorated" do
      let(:fees_params) do
        [
          {
            id: original_fee.id,
            subscription_id: subscription.id,
            units: adjustment[:units],
            unit_amount_cents: adjustment[:unit_amount], # in currency units, despite its name
            invoice_display_name: adjustment[:invoice_display_name]
          }.compact
        ]
      end
      let(:adjusted_subscription_fee) { regenerate_result.invoice.fees.sole.reload }

      before { original_fee.update!(stored_fee_attributes) }

      # Unlike the draft refresh, the precise amount starts from the rounded cents: 2.5 * 1001 = 2502.5
      # Unlike the two other services, a display name without units sets the units and the amounts to 0.
      # This is the current behavior, not a rule to keep.
      it_behaves_like "an adjusted subscription fee",
        precise_amount_for_units: "2502.5",
        omitted_display_name: "Old name",
        display_name_only: {
          units: 0,
          unit_amount_cents: 0,
          precise_unit_amount: "0",
          amount_cents: 0,
          precise_amount_cents: "0"
        }

      context "when the stored fee has several units" do
        let(:adjustment) { {units: 3} }
        let(:stored_fee_attributes) do
          {
            invoice_display_name: "Old name",
            units: 5,
            amount_cents: 6173, # 5 * 1234.5 = 6172.5
            precise_amount_cents: BigDecimal("6172.5"),
            unit_amount_cents: 1235, # 1234.5 rounded half up
            precise_unit_amount: BigDecimal("12.345")
          }
        end

        it "multiplies the rounded unit amount of the stored fee, not its exact unit amount nor its total" do
          expect(adjusted_subscription_fee).to have_attributes(
            units: 3,
            unit_amount_cents: 1235,
            precise_unit_amount: BigDecimal("12.35"), # 1235 / 100
            amount_cents: 3705, # 3 * 1235, and not 3 * 1234.5 = 3703.5 rounded to 3704
            precise_amount_cents: 3705 # 3 * 1235
          )
        end
      end
    end
  end

  context "when the voided invoice is advance_charges" do
    subject(:result) { Invoices::RegenerateFromVoidedService.call(voided_invoice:, fees_params:) }

    let(:tax) { create(:tax, :applied_to_billing_entity, organization:, rate: 8.5) }
    let(:customer) { create(:customer, organization:, payment_provider: "stripe") }
    let(:plan) { create(:plan, organization:, interval: "monthly") }
    let(:subscription) { create(:subscription, organization:, customer:, plan:) }
    let(:charge) do
      create(:standard_charge, plan:, pay_in_advance: true, invoiceable: false, properties: {amount: "10"})
    end
    let(:invoice_type) { :advance_charges }
    let(:voided_invoice) do
      create(
        :invoice,
        :voided,
        :with_subscriptions,
        organization:,
        customer:,
        subscriptions: [subscription],
        currency: "EUR",
        invoice_type:,
        payment_status: :succeeded,
        fees_amount_cents: 1_000,
        taxes_amount_cents: 200,
        total_amount_cents: 1_200
      )
    end
    let(:charge_fee) do
      create(
        :charge_fee,
        invoice: voided_invoice,
        subscription:,
        charge:,
        units: 1,
        unit_amount_cents: 1_000,
        precise_unit_amount: 10,
        amount_cents: 1_000,
        precise_amount_cents: 1_000,
        taxes_amount_cents: 200,
        taxes_precise_amount_cents: 200,
        taxes_rate: 20,
        payment_status: :succeeded
      )
    end
    let(:fees_params) do
      [{id: charge_fee.id, charge_id: charge.id, subscription_id: subscription.id, units: 1, unit_amount_cents: 10}]
    end
    let(:wallet) do
      create(:wallet, :with_inbound_transaction, customer:, balance_cents: 500, credits_balance: 5.0)
    end

    before { tax }

    it "applies the current taxes and charges the payment provider" do
      invoice = result.invoice

      expect(result).to be_success
      expect(invoice).to have_attributes(
        invoice_type: "advance_charges",
        status: "finalized",
        fees_amount_cents: 1_000,
        taxes_amount_cents: 85, # 1000 * 8.5% current tax, not the 20% of the voided fee
        total_amount_cents: 1_085, # 1000 + 85
        payment_status: "pending"
      )
      expect(Invoices::Payments::CreateJob).to have_been_enqueued
        .with(invoice:, payment_provider: :stripe, payment_method_params: {})
      expect(Payments::ManualCreateJob).not_to have_been_enqueued
    end

    context "when the customer has a wallet and an applied coupon" do
      let(:coupon) { create(:coupon, organization:, coupon_type: :fixed_amount, amount_cents: 300) }
      let(:applied_coupon) do
        create(:applied_coupon, customer:, coupon:, amount_cents: 300, frequency: :recurring, frequency_duration: 3,
          frequency_duration_remaining: 3)
      end

      before do
        wallet
        applied_coupon
      end

      it "applies neither of them" do
        invoice = result.invoice

        expect(invoice).to have_attributes(
          coupons_amount_cents: 0,
          prepaid_credit_amount_cents: 0,
          total_amount_cents: 1_085, # 1000 + 1000 * 8.5%, no coupon or wallet deducted
          payment_status: "pending"
        )
        expect(invoice.credits).to be_empty
        expect(WalletTransaction.where(invoice:)).to be_empty
        expect(wallet.reload.balance_cents).to eq(500)
        expect(applied_coupon.reload).to have_attributes(status: "active", frequency_duration_remaining: 3)
      end
    end

    context "when the credit note of the voided invoice covers the whole total" do
      let(:credit_note) do
        create(:credit_note, customer:, invoice: voided_invoice, credit_amount_cents: 1_200, balance_amount_cents: 1_200)
      end

      before { credit_note }

      it "settles the invoice with the credit note" do
        invoice = result.invoice

        expect(invoice).to have_attributes(
          credit_notes_amount_cents: 1_085, # the whole 1000 + 85 total
          total_amount_cents: 0,
          payment_status: "succeeded"
        )
        expect(credit_note.reload.balance_amount_cents).to eq(115) # 1200 - 1085
        expect(Payments::ManualCreateJob).not_to have_been_enqueued
      end
    end

    context "when the credit note of the voided invoice covers part of the total" do
      let(:credit_note) do
        create(:credit_note, customer:, invoice: voided_invoice, credit_amount_cents: 500, balance_amount_cents: 500)
      end

      before { credit_note }

      it "charges the payment provider for the total left after the credit" do
        invoice = result.invoice

        expect(invoice).to have_attributes(
          credit_notes_amount_cents: 500,
          total_amount_cents: 585, # 1000 + 1000 * 8.5% - 500 credit note
          payment_status: "pending"
        )
        expect(credit_note.reload.balance_amount_cents).to eq(0)
        expect(Invoices::Payments::CreateJob).to have_been_enqueued
          .with(invoice:, payment_provider: :stripe, payment_method_params: {})
        expect(Payments::ManualCreateJob).not_to have_been_enqueued
      end
    end

    context "when the voided invoice is a subscription invoice" do
      let(:invoice_type) { :subscription }

      before { wallet }

      it "applies the wallet and charges the payment provider" do
        invoice = result.invoice

        expect(invoice).to have_attributes(
          invoice_type: "subscription",
          prepaid_credit_amount_cents: 500,
          total_amount_cents: 585, # 1000 + 1000 * 8.5% - 500 wallet
          payment_status: "pending"
        )
        expect(WalletTransaction.where(invoice:).count).to eq(1)
        expect(Invoices::Payments::CreateJob).to have_been_enqueued
          .with(invoice:, payment_provider: :stripe, payment_method_params: {})
      end
    end
  end

  context "when the voided invoice was billed from a contract" do
    subject(:result) { Invoices::RegenerateFromVoidedService.call(voided_invoice:, fees_params:) }

    let(:voided_invoice) { create(:invoice, :voided, organization:, customer:) }
    let(:contract_rate_card) do
      create(:contract_rate_card, organization:, contract: create(:contract, organization:, customer:))
    end
    let(:product_fee) do
      create(:fee, invoice: voided_invoice, subscription: nil, fee_type: :product,
        invoiceable: contract_rate_card.rate_card.product, contract: contract_rate_card.contract, contract_rate_card:, rate_card_rate:)
    end
    let(:rate_card_rate) { create(:rate_card_rate, organization:, rate_card: contract_rate_card.rate_card) }
    let(:fees_params) { [{id: product_fee.id, units: 10}] }

    it "refuses to regenerate it" do
      expect(result).to be_failure
      expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
      expect(result.error.code).to eq("product_catalog_invoice_not_regenerable")
      expect(voided_invoice.reload.regenerated_invoice).to be_nil
    end
  end
end
