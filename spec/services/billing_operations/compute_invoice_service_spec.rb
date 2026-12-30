# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillingOperations::ComputeInvoiceService do
  subject(:result) { described_class.call!(invoice:, segments_by_operation: {operation => billing_segments}, context:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:, timezone: "UTC") }
  let(:billing_entity) { create(:billing_entity, organization:) }
  let(:catalog_plan) { create(:catalog_plan, organization:) }
  let(:started_at) { Time.utc(2027, 1, 1) }
  let(:ended_at) { started_at + segment_count.days }
  let(:segment_count) { 1 }
  let(:contract) { create(:contract, organization:, customer:, billing_entity:, catalog_plan:, started_at:, ended_at:) }
  let(:rate_card) { create(:rate_card, organization:, product: create(:product, :fixed, organization:), currency: "USD") }
  let(:contract_rate_card) do
    create(:contract_rate_card, organization:, contract:, rate_card:, units: 1,
      effective_date: started_at.to_date, billing_anchor_date: started_at.to_date)
  end
  let(:invoice) { create(:invoice, :draft, customer:, billing_entity:, invoice_type: :contract, currency: "USD") }
  let(:context) { :draft }
  let(:unit_amount) { "10" }
  let(:operation) do
    segment_count.times do |index|
      create(:rate_card_rate, organization:, rate_card:, effective_from: started_at + index.days, rate_properties: {"amount" => unit_amount})
    end
    schedule = Billing::RateCards::BuildScheduleService.call!(contract_rate_card:).schedule
    planned_operation = BillingOperations::Schedule::PlannedOperation.from_obligation(schedule.obligation_at(started_at))

    BillingOperations::CreateService.call!(contract_rate_card:, action_type: "close_fixed_arrears",
      reason: :periodic_continuation, planned_operation:).operation
  end
  let(:billing_segments) { BillingOperations::ResolveSegmentsService.call!(operation: operation.reload).billing_segments }

  let(:invoice_entity_tax) { create(:tax, organization:, rate: 10) }
  let(:customer_entity_tax) { create(:tax, organization:, rate: 35) }
  let(:plan_tax) { create(:tax, organization:, rate: 20) }
  let(:rate_card_tax) { create(:tax, organization:, rate: 30) }

  before do
    invoice
    billing_segments
  end

  def expect_invoice_taxes(tax:, cents_per_fee:)
    expect(result.invoice).to have_attributes(
      fees_amount_cents: 1_000 * segment_count,
      taxes_amount_cents: cents_per_fee * segment_count,
      total_amount_cents: (1_000 + cents_per_fee) * segment_count
    )
    persisted_fees = invoice.fees.reload
    expect(persisted_fees.map { |fee| [fee.amount_cents, fee.taxes_amount_cents, fee.applied_taxes.map { [it.tax_code, it.amount_cents] }] })
      .to eq([[1_000, cents_per_fee, tax ? [[tax.code, cents_per_fee]] : []]] * segment_count)
  end

  # The computed fees keep the applied taxes they were saved with, so totals do not read them again.
  def expect_no_applied_tax_read(queries)
    expect(queries.grep(/SELECT .* FROM "fees_taxes"/)).to be_empty
  end

  def tax_source_reads(queries)
    queries.grep(/SELECT .* FROM "(?:taxes|rate_cards_taxes|contracts_taxes|plans_taxes|customers_taxes|billing_entities_taxes)"/)
  end

  it "invoices fees with no taxes when no source applies" do
    queries = ActiveRecord::Base.uncached { capture_sql { result } }

    expect_no_applied_tax_read(queries)
    expect_invoice_taxes(tax: nil, cents_per_fee: 0)
  end

  it "keeps the computed fee instances on the invoice" do
    computed_fees = result.outputs.values.flatten

    expect(computed_fees).not_to be_empty
    expect(result.invoice.fees.map(&:object_id)).to match_array(computed_fees.map(&:object_id))
  end

  context "when the invoice already has another fee" do
    let(:other_fee) { create(:fee, invoice:, organization:, billing_entity:, amount_cents: 500) }

    before { other_fee }

    it "keeps it with the computed fees" do
      computed_fees = result.outputs.values.flatten

      expect(result.invoice.fees.map(&:id)).to match_array(computed_fees.map(&:id) + [other_fee.id])
      expect(result.invoice.fees_amount_cents).to eq(1_500) # $10 computed fee + $5 other fee
    end

    context "when a concurrent refresh deletes it after its id is read" do
      before do
        allow(invoice.association(:fees)).to receive(:scope).and_wrap_original do |original|
          original.call.tap do |scope|
            allow(scope).to receive(:pluck).and_wrap_original { |pluck, *args| pluck.call(*args).tap { other_fee.delete } }
          end
        end
      end

      it "keeps the fees that remain" do
        expect(result.invoice.fees).to match_array(result.outputs.values.flatten)
        expect(result.invoice.fees_amount_cents).to eq(1_000) # $10 computed fee
      end
    end
  end

  context "when the contract doesn't follow its plan, which has taxes" do
    let(:contract) { create(:contract, organization:, customer:, billing_entity:, catalog_plan:, sync_from_plan: false, started_at:, ended_at:) }

    before do
      create(:plan_applied_tax, :catalog_plan, organization:, catalog_plan:, tax: plan_tax)
      create(:billing_entity_applied_tax, organization:, billing_entity:, tax: invoice_entity_tax)
    end

    it "takes no tax from the plan" do
      expect_invoice_taxes(tax: invoice_entity_tax, cents_per_fee: 100) # 10% of $10.
    end
  end

  context "with different invoice and customer billing entities" do
    before do
      create(:billing_entity_applied_tax, organization:, billing_entity:, tax: invoice_entity_tax)
      create(:billing_entity_applied_tax, organization:, billing_entity: customer.billing_entity, tax: customer_entity_tax)
    end

    shared_examples "bounded tax-source reads" do
      it "uses the fee's billing entity taxes without repeating tax-source queries per fee" do
        queries = ActiveRecord::Base.uncached { capture_sql { result } }

        # 10 = 2 rate-card + 1 contract + 1 plan + 1 customer + 2 billing-entity link reads,
        # plus 2 tax-record reads by the preloaders and 1 invoice tax lookup.
        expect(tax_source_reads(queries).size).to be <= 10
        expect_no_applied_tax_read(queries)
        expect_invoice_taxes(tax: invoice_entity_tax, cents_per_fee: 100) # 10% of $10.
      end
    end

    it_behaves_like "bounded tax-source reads"

    context "with seven daily price segments on the same card" do
      let(:segment_count) { 7 }

      it_behaves_like "bounded tax-source reads"
    end

    context "with three daily price segments on the same card" do
      let(:segment_count) { 3 }

      it "keeps the zero-create and final-update applied-tax audit history", versioning: true do
        ActiveRecord::Base.uncached { result }

        expect_invoice_taxes(tax: invoice_entity_tax, cents_per_fee: 100) # 10% of $10.
        expect(invoice.fees.map(&:taxes_precise_amount_cents)).to eq([100.to_d] * 3)
        applied_taxes = Fee::AppliedTax.where(organization:, fee_id: invoice.fees.map(&:id))
        expect(applied_taxes.size).to eq(3)

        applied_taxes.each do |tax|
          expect(tax).to have_attributes(tax_code: invoice_entity_tax.code, amount_cents: 100, precise_amount_cents: 100.to_d)
          events = tax.versions.pluck(:event)
          expect(events).to match_array(%w[create update])
          expect(tax.versions.where(event: "update").sole.reify.amount_cents).to eq(0)
        end
      end
    end

    context "when the catalog plan has its own tax" do
      before { create(:plan_applied_tax, organization:, plan: nil, catalog_plan:, tax: plan_tax) }

      it "prefers the plan tax to the fee's billing entity tax" do
        expect_invoice_taxes(tax: plan_tax, cents_per_fee: 200) # 20% of $10.
      end

      context "when the rate card also has a tax" do
        before do
          create(:rate_card_applied_tax, organization:, rate_card:, tax: rate_card_tax)
          create(:customer_applied_tax, customer:, tax: create(:tax, organization:, rate: 25))
        end

        it "prefers the rate card tax to plan, customer, and entity taxes" do
          expect_invoice_taxes(tax: rate_card_tax, cents_per_fee: 300) # 30% of $10.
        end
      end
    end

    context "when the contract has its own tax" do
      let(:contract_tax) { create(:tax, organization:, rate: 25) }

      before do
        create(:plan_applied_tax, organization:, plan: nil, catalog_plan:, tax: plan_tax)
        create(:contract_applied_tax, contract:, tax: contract_tax)
      end

      it "prefers the contract tax to the plan tax" do
        expect_invoice_taxes(tax: contract_tax, cents_per_fee: 250) # 25% of $10.
      end

      it "prefers the rate card tax to the contract tax" do
        create(:rate_card_applied_tax, organization:, rate_card:, tax: rate_card_tax)

        expect_invoice_taxes(tax: rate_card_tax, cents_per_fee: 300) # 30% of $10.
      end

      it "reads the contract's current taxes when refreshing the same draft after they change" do
        expect_invoice_taxes(tax: contract_tax, cents_per_fee: 250) # 25% of $10.
        operation.update!(invoice:, processed_at: ended_at)
        Contracts::ApplyTaxesService.call!(contract:, tax_codes: [])
        Contracts::FlagDraftInvoicesForRefreshService.call!(contract:)

        expect(invoice.reload.ready_to_be_refreshed).to be(true)
        expect(Invoices::RefreshDraftService.call(invoice:)).to be_success
        expect(invoice).to have_attributes(taxes_amount_cents: 200, total_amount_cents: 1_200) # the plan's 20% of $10.
        expect(invoice.fees.sole.applied_taxes.map(&:tax_code)).to eq([plan_tax.code])
      end
    end

    it "reads current billing entity taxes when refreshing the same draft after a tax edit" do
      expect_invoice_taxes(tax: invoice_entity_tax, cents_per_fee: 100) # 10% of $10.
      operation.update!(invoice:, processed_at: ended_at)
      invoice_entity_tax.update!(rate: 15)

      expect(Invoices::RefreshDraftService.call(invoice:)).to be_success
      expect(invoice).to have_attributes(taxes_amount_cents: 150, total_amount_cents: 1_150) # 15% of $10.
      expect(invoice.fees.sole).to have_attributes(taxes_amount_cents: 150)
    end
  end

  context "with a contract wallet" do
    let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
    let(:catalog_plan) { create(:catalog_plan, organization:, currency: "USD") }
    let(:context) { :finalize }
    let(:wallet) { create(:catalog_wallet, organization:, customer:, contract:, currency: "USD", balance_cents: credit) }
    let(:credit) { 600 }

    before do
      create(:catalog_wallet_transaction, organization:, catalog_wallet: wallet, credit_amount_cents: credit, settled_at: started_at)
    end

    context "with credit taxed on purchase" do
      let(:wallet) do
        create(:catalog_wallet, organization:, customer:, contract:, currency: "USD", balance_cents: credit, tax_application: "tax_on_purchase")
      end

      before { create(:plan_applied_tax, organization:, plan: nil, catalog_plan:, tax: plan_tax) }

      it "books the plan's tax only on the remaining four dollars" do
        expect(result.invoice.reload).to have_attributes(
          prepaid_credit_before_tax_amount_cents: 600, prepaid_credit_after_tax_amount_cents: 0, prepaid_credit_amount_cents: 0,
          sub_total_excluding_taxes_amount_cents: 400, taxes_amount_cents: 80, total_amount_cents: 480
        )
        expect(invoice.fees.sole).to have_attributes(precise_wallet_coverage_before_tax_amount_cents: 600,
          taxes_amount_cents: 80, taxes_precise_amount_cents: 80)
        expect(invoice.fees.sole.applied_taxes.sole.amount_cents).to eq(80)
        expect(invoice.applied_taxes.sole).to have_attributes(fees_amount_cents: 400, amount_cents: 80)
        expect(wallet.reload.balance_cents).to be_zero
      end

      context "with a second wallet paying after tax" do
        let(:second) { create(:catalog_wallet, organization:, customer:, contract:, currency: "USD", balance_cents: 900, priority: 1) }

        before { create(:catalog_wallet_transaction, organization:, catalog_wallet: second, credit_amount_cents: 900) }

        it "pays only the remainder and its tax, regardless of wallet priority" do
          expect(result.invoice.reload).to have_attributes(
            prepaid_credit_before_tax_amount_cents: 600, prepaid_credit_after_tax_amount_cents: 480,
            prepaid_credit_amount_cents: 0, total_amount_cents: 0, payment_status: "succeeded"
          )
          expect(invoice.fees.sole).to have_attributes(precise_wallet_coverage_before_tax_amount_cents: 600,
            precise_wallet_coverage_after_tax_amount_cents: 480)
          expect(second.reload.balance_cents).to eq(900 - 480)
        end

        context "with a credit note" do
          before do
            create(:credit_note, customer:, invoice: create(:invoice, customer:, currency: "USD"), balance_amount_cents: 300,
              balance_amount_currency: "USD", total_amount_currency: "USD", credit_amount_currency: "USD")
          end

          it "uses the credit note between stages" do
            expect(result.invoice.reload).to have_attributes(credit_notes_amount_cents: 300,
              prepaid_credit_before_tax_amount_cents: 600, prepaid_credit_after_tax_amount_cents: 480 - 300, total_amount_cents: 0)
          end
        end

        context "when the first wallet covers everything" do
          let(:credit) { 1_500 }

          it "charges no tax and leaves the second wallet untouched" do
            expect(result.invoice.reload).to have_attributes(prepaid_credit_before_tax_amount_cents: 1_000,
              prepaid_credit_after_tax_amount_cents: 0, taxes_amount_cents: 0, total_amount_cents: 0)
            expect(second.transactions.outbound).to be_empty
            expect(wallet.reload.balance_cents).to eq(500)
          end
        end
      end

      context "when computing a draft with before-tax credit" do
        let(:context) { :draft }

        it "taxes the full fee and makes no ledger entry" do
          expect(result.invoice.reload).to have_attributes(prepaid_credit_before_tax_amount_cents: 0,
            taxes_amount_cents: 200, total_amount_cents: 1_200)
          expect(invoice.fees.sole.precise_wallet_coverage_before_tax_amount_cents).to be_zero
          expect(wallet.transactions.outbound).to be_empty
        end
      end

      context "with a tax provider" do
        before { create(:anrok_customer, integration: create(:anrok_integration, organization:), customer:) }

        it "defers partial coverage without debiting" do
          expect { result }.to have_enqueued_job_after_commit(Invoices::ProviderTaxes::PullTaxesAndApplyJob)
          expect(invoice.reload).to have_attributes(tax_status: "pending", prepaid_credit_before_tax_amount_cents: 0)
          expect(wallet.transactions.outbound).to be_empty
        end

        context "when the entire fee was taxed on purchase" do
          let(:credit) { 1_500 }

          it "clears a failed draft tax status without requesting taxes again" do
            invoice.update!(tax_status: :failed)

            expect { result }.not_to have_enqueued_job(Invoices::ProviderTaxes::PullTaxesAndApplyJob)
            expect(invoice.reload).to have_attributes(prepaid_credit_before_tax_amount_cents: 1_000,
              taxes_amount_cents: 0, total_amount_cents: 0, payment_status: "succeeded", tax_status: "succeeded")
            expect(wallet.reload.balance_cents).to eq(500)
          end

          context "when refreshing a draft" do
            let(:context) { :draft }

            it "requests taxes without spending the available credit" do
              expect { result }.to have_enqueued_job_after_commit(Invoices::ProviderTaxes::PullTaxesAndApplyJob)
              expect(invoice.reload).to have_attributes(status: "draft", tax_status: "pending", prepaid_credit_before_tax_amount_cents: 0)
              expect(wallet.transactions.outbound).to be_empty
            end
          end
        end
      end

      context "when waiting for VIES" do
        let(:billing_entity) { create(:billing_entity, organization:, eu_tax_management: true) }
        let(:customer) { create(:customer, organization:, billing_entity:, timezone: "UTC") }

        before { create(:pending_vies_check, customer:) }

        it "waits for the check before spending" do
          expect(result.invoice.reload).to have_attributes(tax_status: "pending", prepaid_credit_before_tax_amount_cents: 0)
          expect(wallet.transactions.outbound).to be_empty
        end
      end
    end

    it "pays the finalized invoice from the wallet, after tax" do
      expect(result.invoice).to have_attributes(
        prepaid_credit_after_tax_amount_cents: 600,
        prepaid_credit_amount_cents: 0,
        total_amount_cents: 1_000 - 600, # the fixed fee, no tax, minus the wallet's credit
        payment_status: "pending"
      )
      expect(invoice.reload.total_amount_cents).to eq(1_000 - 600)
      expect(invoice.fees.sole.precise_wallet_coverage_after_tax_amount_cents).to eq(600)
      expect(wallet.reload.balance_cents).to eq(0)
    end

    context "when the wallet holds more than the invoice" do
      let(:credit) { 1_500 }

      it "pays the whole invoice and marks it paid" do
        expect(result.invoice).to have_attributes(prepaid_credit_after_tax_amount_cents: 1_000, total_amount_cents: 0, payment_status: "succeeded")
        expect(wallet.reload.balance_cents).to eq(1_500 - 1_000)
      end
    end

    context "with a tax on the rate card" do
      let(:credit) { 1_500 }

      before { create(:rate_card_applied_tax, organization:, rate_card:, tax: rate_card_tax) }

      it "pays the fee and its tax" do
        expect(result.invoice).to have_attributes(
          taxes_amount_cents: 300, # 30% of $10
          prepaid_credit_after_tax_amount_cents: 1_000 + 300,
          total_amount_cents: 0
        )
        expect(invoice.fees.sole.precise_wallet_coverage_after_tax_amount_cents).to eq(1_000 + 300)
        expect(wallet.reload.balance_cents).to eq(1_500 - 1_300)
      end
    end

    context "with a credit note of the customer" do
      let(:credit) { 1_500 }

      before do
        create(:credit_note, customer:, invoice: create(:invoice, customer:, currency: "USD"), balance_amount_cents: 300,
          balance_amount_currency: "USD", total_amount_currency: "USD", credit_amount_currency: "USD")
      end

      it "pays what the credit note leaves" do
        expect(result.invoice).to have_attributes(prepaid_credit_after_tax_amount_cents: 1_000 - 300, total_amount_cents: 0)
        expect(wallet.reload.balance_cents).to eq(1_500 - (1_000 - 300))
      end
    end

    context "with a credit note spread over each fee's own rounded tax" do
      let(:credit) { 1_500 }
      let(:segment_count) { 2 }
      let(:unit_amount) { "10.03" }

      before do
        create(:rate_card_applied_tax, organization:, rate_card:, tax: plan_tax)
        create(:credit_note, customer:, invoice: create(:invoice, customer:, currency: "USD"), balance_amount_cents: 2_400,
          balance_amount_currency: "USD", total_amount_currency: "USD", credit_amount_currency: "USD")
      end

      it "pays what the credit note leaves on the invoice" do
        expect(result.invoice).to have_attributes(
          taxes_amount_cents: 401, # 20% of 2 x 1,003, rounded once, while each fee's own tax rounds to 201
          credit_notes_amount_cents: 2_400,
          prepaid_credit_after_tax_amount_cents: (2 * 1_003) + 401 - 2_400, # the fees and the invoice's tax, less the credit note
          total_amount_cents: 0
        )
      end
    end

    context "when computing a draft" do
      let(:context) { :draft }

      it "applies no wallet credit, as v1" do
        expect(result.invoice).to have_attributes(prepaid_credit_after_tax_amount_cents: 0, total_amount_cents: 1_000)
        expect(wallet.reload.balance_cents).to eq(600)
      end
    end

    context "without the catalog_wallets flag" do
      let(:organization) { create(:organization, feature_flags: %w[product_catalog]) }

      it "applies no wallet credit" do
        expect(result.invoice).to have_attributes(prepaid_credit_after_tax_amount_cents: 0, total_amount_cents: 1_000)
        expect(wallet.reload.balance_cents).to eq(600)
      end
    end

    context "when the customer has a tax provider" do
      before { create(:anrok_customer, integration: create(:anrok_integration, organization:), customer:) }

      it "leaves the wallet to the provider tax job" do
        expect(result.invoice).to have_attributes(tax_status: "pending", prepaid_credit_after_tax_amount_cents: 0)
        expect(wallet.reload.balance_cents).to eq(600)
      end
    end
  end

  context "with metered products on several cards" do
    subject(:result) { described_class.call!(invoice:, segments_by_operation:, context:) }

    let(:card_count) { 3 }
    let(:min_amount_cents) { 0 }
    let(:metered_cards) do
      Array.new(card_count) do
        metric = create(:billable_metric, organization:, aggregation_type: :count_agg)
        product = create(:product, :metered, organization:, billable_metric: metric)
        card_rate_card = create(:rate_card, organization:, product:, currency: "USD")
        create(:rate_card_rate, organization:, rate_card: card_rate_card, effective_from: started_at, rate_properties: {"amount" => "10"},
          min_amount_cents:)
        create(:event, organization:, customer:, external_subscription_id: contract.external_id,
          code: metric.code, timestamp: started_at + 1.hour, properties: {})
        create(:contract_rate_card, organization:, contract:, rate_card: card_rate_card, units: 1,
          effective_date: started_at.to_date, billing_anchor_date: started_at.to_date)
      end
    end
    let(:segments_by_operation) do
      metered_cards.to_h do |card|
        schedule = Billing::RateCards::BuildScheduleService.call!(contract_rate_card: card).schedule
        planned_operation = BillingOperations::Schedule::PlannedOperation.from_obligation(schedule.obligation_at(started_at))
        card_operation = BillingOperations::CreateService.call!(contract_rate_card: card, action_type: card.periodic_billing_action,
          reason: :periodic_continuation, planned_operation:).operation
        [card_operation, BillingOperations::ResolveSegmentsService.call!(operation: card_operation.reload).billing_segments]
      end
    end
    let(:billing_segments) { segments_by_operation.values.flatten }
    let(:computed_fees) { [] }

    before do
      # Fees::ChargeService creates each metered fee: later saves of it are the ones under test.
      allow(Fees::ChargeService).to receive(:call!).and_wrap_original do |original, **args|
        original.call(**args).tap do |charge_result|
          charge_result.fees.each { allow(it).to receive(:save!).and_call_original }
          computed_fees.concat(charge_result.fees)
        end
      end
    end

    it "bills each card without reading applied taxes or saving unchanged fees again" do
      queries = ActiveRecord::Base.uncached { capture_sql { result } }

      expect(result.invoice).to have_attributes(fees_amount_cents: 1_000 * card_count, taxes_amount_cents: 0) # one event at $10 per card
      expect(computed_fees.size).to eq(card_count)
      expect(computed_fees).to all(have_received(:save!).exactly(0).times)
      expect_no_applied_tax_read(queries)
    end

    context "with a billing entity tax" do
      before { create(:billing_entity_applied_tax, organization:, billing_entity:, tax: invoice_entity_tax) }

      shared_examples "metered fees taxed once" do
        it "saves each fee once for its taxes without reading tax sources per fee" do
          queries = ActiveRecord::Base.uncached { capture_sql { result } }

          expect(result.invoice).to have_attributes(fees_amount_cents: 1_000 * card_count, taxes_amount_cents: 100 * card_count) # 10% of $10
          expect(invoice.fees.reload.map { [it.taxes_amount_cents, it.applied_taxes.map(&:tax_code)] })
            .to eq([[100, [invoice_entity_tax.code]]] * card_count)
          expect(computed_fees).to all(have_received(:save!).once)
          expect_no_applied_tax_read(queries)
          # 7 = rate-card, contract, plan, customer and billing-entity link reads by the preloader,
          # 1 tax-record read by it and 1 invoice tax lookup, whatever the number of cards.
          expect(tax_source_reads(queries).size).to eq(7)
        end
      end

      it_behaves_like "metered fees taxed once"

      it "keeps the stored applied taxes of fees an earlier run created" do
        result
        computed_fees.clear
        # The earlier run's fees stay on the invoice, so the charge service returns them. Invoice taxes are recomputed.
        invoice.applied_taxes.destroy_all

        rerun = described_class.call!(invoice: invoice.reload, segments_by_operation:, context:)

        expect(rerun.invoice.taxes_amount_cents).to eq(100 * card_count) # 10% of $10, applied once
        expect(invoice.fees.reload.map { it.applied_taxes.count }).to eq([1] * card_count)
        expect(computed_fees.size).to eq(card_count)
        expect(computed_fees).to all(have_received(:save!).exactly(0).times)
      end

      context "with a minimum above the usage" do
        let(:min_amount_cents) { 1_500 }

        shared_examples "true-up fees taxed from their parent's records" do
          it "taxes each true-up fee without loading its parent's records again" do
            queries = ActiveRecord::Base.uncached { capture_sql { result } }

            # $10 of usage and a $5 true-up to the $15 minimum per card, taxed at 10%
            expect(result.invoice).to have_attributes(fees_amount_cents: 1_500 * card_count, taxes_amount_cents: 150 * card_count)
            expect(computed_fees.size).to eq(2 * card_count)
            expect(tax_source_reads(queries).size).to eq(7)
            expect(queries.grep(/FROM "(rate_card_rates|invoices)" WHERE "\1"\."id" = /)).to be_empty
          end
        end

        it_behaves_like "true-up fees taxed from their parent's records"

        context "with six cards" do
          let(:card_count) { 6 }

          it_behaves_like "true-up fees taxed from their parent's records"
        end
      end

      context "with six cards" do
        let(:card_count) { 6 }

        it_behaves_like "metered fees taxed once"
      end
    end
  end

  context "when the customer has a tax provider" do
    let(:customer) { create(:customer, organization:, timezone: "UTC", finalize_zero_amount_invoice:) }
    let(:finalize_zero_amount_invoice) { "skip" }
    let(:context) { :finalize }
    let(:expected_status) { "pending" }

    before do
      create(:anrok_customer, integration: create(:anrok_integration, organization:), customer:)
      create(:rate_card_applied_tax, organization:, rate_card:, tax: rate_card_tax)
      create(:plan_applied_tax, organization:, plan: nil, catalog_plan:, tax: plan_tax)
      create(:customer_applied_tax, customer:, tax: customer_entity_tax)
      create(:billing_entity_applied_tax, organization:, billing_entity:, tax: invoice_entity_tax)
    end

    shared_examples "deferred provider taxes" do
      it "enqueues the provider job after commit without reading local taxes" do
        queries = ActiveRecord::Base.uncached do
          capture_sql do
            expect { result }.to have_enqueued_job_after_commit(Invoices::ProviderTaxes::PullTaxesAndApplyJob).with(invoice:)
          end
        end

        expect(tax_source_reads(queries)).to be_empty
        expect(queries.grep(/SELECT .* FROM "fees_taxes"/)).to be_empty
        expect(result.invoice).to have_attributes(status: expected_status, tax_status: "pending", taxes_amount_cents: 0)
        expect(result.invoice.fees.sole).to have_attributes(taxes_amount_cents: 0)
      end
    end

    it_behaves_like "deferred provider taxes"

    context "when computing a draft" do
      let(:context) { :draft }
      let(:expected_status) { "draft" }

      it_behaves_like "deferred provider taxes"
    end

    context "with a zero amount invoice" do
      let(:unit_amount) { "0" }

      it "uses local taxes when skipping zero amount finalization" do
        queries = ActiveRecord::Base.uncached do
          capture_sql do
            expect { result }.not_to have_enqueued_job(Invoices::ProviderTaxes::PullTaxesAndApplyJob)
          end
        end

        expect(tax_source_reads(queries)).not_to be_empty
        expect(result.invoice).to have_attributes(fees_amount_cents: 0, taxes_amount_cents: 0, total_amount_cents: 0)
        fee = result.invoice.fees.sole
        expect(fee).to have_attributes(amount_cents: 0, taxes_amount_cents: 0)
        expect(fee.applied_taxes.sole).to have_attributes(tax_code: rate_card_tax.code, tax_rate: rate_card_tax.rate, amount_cents: 0)
      end

      context "when finalizing zero amount invoices" do
        let(:finalize_zero_amount_invoice) { "finalize" }

        it_behaves_like "deferred provider taxes"
      end
    end
  end
end
