# frozen_string_literal: true

require "rails_helper"

RSpec.describe Contracts::CreateService, :capture_kafka_messages do
  subject(:result) { described_class.call(organization:, params:) }

  let(:organization) { create(:organization, feature_flags: ["product_catalog"]) }
  let(:customer) { create(:customer, organization:) }
  let(:catalog_plan) { create(:catalog_plan, organization:) }

  let(:params) do
    {
      external_customer_id: customer.external_id,
      external_id: "contract-1",
      code: "initial",
      plan_code: catalog_plan.code
    }
  end

  it "creates an active contract on the plan and materializes its rate cards" do
    rate_card = create(:rate_card, organization:)
    plan_rate_card = create(:plan_rate_card, organization:, catalog_plan:, rate_card:, units: 5)
    create(:rate_phase, organization:, plan_rate_card:, position: 1)

    expect { result }.to change(Contract, :count).by(1).and change(ContractRateCard, :count).by(1)

    contract = result.contract
    expect(contract).to have_attributes(
      customer:,
      catalog_plan:,
      external_id: "contract-1",
      code: "initial",
      status: "active"
    )
    expect(contract.started_at).to be_within(5.seconds).of(Time.current)
    expect(contract.applied_rate_cards.sole.rate_card).to eq(rate_card)
    expect(contract.applied_rate_cards.sole.terms.sole.units).to eq(5)
    expect(contract.applied_rate_cards.sole.billing_operations).to be_empty
  end

  context "when the organization is pending deletion" do
    let(:organization) { create(:organization, feature_flags: ["product_catalog"], deletion_requested_at: Time.current) }

    it "refuses the contract" do
      expect { result }.not_to change(Contract, :count)

      expect(result.error).to be_a(BaseService::ForbiddenFailure)
      expect(result.error.code).to eq("organization_pending_deletion")
    end
  end

  context "when the billing schedule is locked" do
    before { allow(Customers::LockService).to receive(:call).and_raise(BaseLockService::FailedToAcquireLock) }

    it "returns a concurrency failure without creating a contract" do
      expect { result }.not_to change(Contract, :count)
      expect(result.error).to be_a(BaseService::LockAcquisitionFailure)
    end
  end

  context "when creating an active contract with a priced rate card" do
    let(:product) { create(:product, :fixed, organization:) }
    let(:rate_card) { create(:rate_card, organization:, product:, billing_timing: "advance") }

    before do
      plan_rate_card = create(:plan_rate_card, organization:, catalog_plan:, rate_card:, units: 5)
      create(:rate_phase, organization:, plan_rate_card:, position: 1)
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.zone.parse("2026-01-01"), billing_interval_count: 1, billing_interval_unit: "month")
    end

    it "persists the initial operation and cursor atomically" do
      expect { result }.to change(BillingOperation, :count).by(1)
      expect(result.contract.applied_rate_cards.sole.next_billing_at).to be_present
      expect(result.contract.applied_rate_cards.sole.billing_operations.sole.reason).to eq("contract_activation")
    end
  end

  context "when immediately activating a plan with several priced rate cards" do
    let(:billing_entity) { create(:billing_entity, organization:, timezone: "UTC") }
    let(:customer) { create(:customer, organization:, billing_entity:, timezone: nil) }
    let(:started_at) { Time.utc(2026, 9, 1) }
    let(:params) { super().merge(started_at: started_at.iso8601) }
    let(:fixed_product) { create(:product, :fixed, organization:) }
    let(:advance_card) { create(:rate_card, :advance, organization:, product: fixed_product) }
    let(:advance_rate) { create(:rate_card_rate, organization:, rate_card: advance_card, effective_from: started_at) }
    let(:arrears_rates) do
      Array.new(2) do
        rate_card = create(:rate_card, organization:)
        create(:rate_card_rate, organization:, rate_card:, effective_from: started_at)
      end
    end
    let(:rates) { [advance_rate, *arrears_rates] }

    around { |example| travel_to(started_at + 12.hours) { example.run } }

    before do
      params
      rates.each do |rate|
        plan_rate_card = create(:plan_rate_card, organization:, catalog_plan:, rate_card: rate.rate_card, units: 5)
        cadence = (rate == advance_rate) ? "week" : "month"
        rate_override = create(:rate_override, organization:, billing_interval_count: 1, billing_interval_unit: cadence)
        create(:rate_phase, organization:, plan_rate_card:, rate_override:)
      end

      allow(Billing::RateCards::BuildScheduleService).to receive(:call!).and_call_original
      allow(ContractRateCards::ResetBillingClockService).to receive(:call!).and_call_original
    end

    it "builds and initializes each schedule once, persisting only the due operation" do
      expect { result }.to change(BillingOperation, :count).by(1)
      expect(result.contract).to be_active

      cards = result.contract.applied_rate_cards.index_by(&:rate_card_id)
      rates.each do |rate|
        card = cards.fetch(rate.rate_card_id)
        expect(Billing::RateCards::BuildScheduleService).to have_received(:call!).with(contract_rate_card: card).once
        expect(ContractRateCards::ResetBillingClockService).to have_received(:call!).with(hash_including(contract_rate_card: card)).once
      end

      card = cards.fetch(advance_card.id)
      expect(card.next_billing_at).to eq(started_at)
      operation = card.billing_operations.sole
      expect(operation).to have_attributes(
        reason: "contract_activation", action_type: "renew_fixed_advance", billing_at: started_at,
        target_cycle_started_at: started_at, coverage_started_at: started_at, coverage_ended_at: Time.utc(2026, 9, 8)
      )
      expect(operation.segments.sole).to have_attributes(
        position: 0, rate_card_rate: advance_rate, rate_override: card.rate_phases.sole.rate_override,
        started_at:, ended_at: Time.utc(2026, 9, 8), proration_ratio: 1
      )
      arrears_rates.each do |rate|
        arrears_card = cards.fetch(rate.rate_card_id)
        expect(arrears_card.next_billing_at).to eq(Time.utc(2026, 10, 1))
        expect(arrears_card.billing_operations).to be_empty
      end
    end

    it "loads scheduling associations in batches rather than once per card" do
      table_loads = Hash.new(0)
      capture_loads = lambda do |_name, _start, _finish, _id, payload|
        next if payload[:cached] || payload[:name] == "SCHEMA"

        table = payload[:sql][/SELECT .*? FROM "([^"]+)"/m, 1]
        table_loads[table] += 1 if table
      end

      ActiveSupport::Notifications.subscribed(capture_loads, "sql.active_record") do
        ActiveRecord::Base.uncached { expect(result).to be_success }
      end

      # Each stage can load the catalog associations once. Activation reloads the
      # contract, so allow one customer/entity lookup before, during and after that lock.
      %w[rate_cards rate_card_rates products billable_metrics].each do |table|
        expect(table_loads[table]).to be_between(1, 2), "#{table} loads: #{table_loads[table]}"
      end
      %w[customers billing_entities].each do |table|
        expect(table_loads[table]).to be_between(1, 3), "#{table} loads: #{table_loads[table]}"
      end
    end
  end

  context "when initial cursor persistence fails" do
    let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
    let(:invalid_contract) { organization.contracts.new(customer:) }
    let(:operation_writes) { [] }
    let(:first_product) { create(:product, :fixed, organization:) }
    let(:first_rate_card) { create(:rate_card, organization:, product: first_product, billing_timing: "advance") }
    let(:second_product) { create(:product, :fixed, organization:) }
    let(:second_rate_card) { create(:rate_card, organization:, product: second_product, billing_timing: "advance") }
    let(:rate_cards) { [first_rate_card, second_rate_card] }

    before do
      create(:plan_wallet, organization:, catalog_plan:)
      rate_cards.each do |rate_card|
        plan_rate_card = create(:plan_rate_card, organization:, catalog_plan:, rate_card:)
        create(:rate_phase, organization:, plan_rate_card:, position: 1)
        create(:rate_card_rate, organization:, rate_card:, effective_from: Time.zone.parse("2026-01-01"), billing_interval_count: 1, billing_interval_unit: "month")
      end

      allow(ContractRateCards::ResetBillingClockService).to receive(:call!).and_wrap_original do |original, **attributes|
        operation_writes << attributes
        raise ActiveRecord::RecordInvalid.new(invalid_contract) if operation_writes.size == 2

        original.call(**attributes)
      end
    end

    it "rolls back the contract, its cards and the copied wallet without sending events" do
      expect { result }.not_to change(Contract, :count)
      expect(BillingOperation.count).to eq(0)
      expect(CatalogWallet.count).to eq(0)
      expect(SendWebhookJob).not_to have_been_enqueued
      expect(result).not_to be_success
    end
  end

  context "when creating a pending contract with a priced rate card" do
    let(:params) { super().merge(started_at: 1.month.from_now.iso8601) }
    let(:product) { create(:product, :fixed, organization:) }
    let(:rate_card) { create(:rate_card, organization:, product:) }

    around { |example| travel_to(Time.utc(2026, 9, 1, 12)) { example.run } }

    before do
      plan_rate_card = create(:plan_rate_card, organization:, catalog_plan:, rate_card:)
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.zone.parse("2026-01-01"), billing_interval_count: 1, billing_interval_unit: "month")
      create(:rate_phase, organization:, plan_rate_card:, position: 1)
    end

    it "seeds the clock without creating operations before activation" do
      expect { result }.not_to change(BillingOperation, :count)
      expect(result.contract).to be_pending
      expect(result.contract.applied_rate_cards.sole.next_billing_at).to eq(Time.utc(2026, 11, 1))
    end

    context "when the start arrives during materialization" do
      let(:started_at) { Time.utc(2026, 9, 2) }
      let(:params) { super().merge(started_at: started_at.iso8601) }

      before do
        allow(Contracts::MaterializeRateCardsService).to receive(:call!).and_wrap_original do |original, **attributes|
          materialization = original.call(**attributes)
          travel_to(started_at)
          materialization
        end
      end

      it "activates the new contract at the end of creation" do
        expect(result).to be_success
        expect(result.contract).to be_active
        expect(result.contract.applied_rate_cards.sole.next_billing_at).to eq(Time.utc(2026, 10, 2))
      end
    end

    context "when the start has arrived but the contract is not eligible to activate" do
      let(:params) { super().merge(started_at: "2026-09-01T00:00:00Z") }

      before do
        allow(organization.contracts).to receive(:new).and_wrap_original do |original, attributes|
          contract = original.call(attributes)
          allow(contract).to receive(:activation_due?).and_return(false)
          contract
        end
      end

      it "initializes the clock without activating the contract" do
        expect { result }.not_to change(BillingOperation, :count)
        expect(result).to be_success
        expect(result.contract).to be_pending
        expect(result.contract.applied_rate_cards.sole.next_billing_at).to eq(Time.utc(2026, 10, 1))
      end
    end
  end

  it "publishes created and started with the same post-materialization snapshot when immediately active" do
    rate_card = create(:rate_card, organization:)
    plan_rate_card = create(:plan_rate_card, organization:, catalog_plan:, rate_card:, units: 5)
    create(:rate_phase, organization:, plan_rate_card:, position: 1)
    section = create(:invoice_custom_section, organization:)
    params[:invoice_custom_section] = {invoice_custom_section_ids: [section.id]}

    expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).exactly(2).times

    contract = result.contract
    expect(SendWebhookJob).to have_been_enqueued.with("contract.created", contract)
    expect(SendWebhookJob).to have_been_enqueued.with("contract.started", contract)
    expect(contract.applied_rate_cards.sole.rate_phases.size).to eq(1)
    expect(contract.selected_invoice_custom_sections).to be_present
    expect(Utils::ActivityLog).to have_produced("contract.created").with(contract).after_commit
    expect(Utils::ActivityLog).to have_produced("contract.started").with(contract).after_commit
  end

  it "produces created before started activities", transaction: false do
    customer
    catalog_plan
    allow(Utils::ActivityLog).to receive(:available?).and_return(true)

    result

    activity_types = kafka_messages.map do |message|
      JSON.parse(message[:payload]).fetch("activity_type")
    end
    expect(activity_types).to eq(%w[contract.created contract.started])
  end

  context "when the surrounding transaction rolls back" do
    before do
      allow(Utils::ActivityLog).to receive(:available?).and_return(true)
    end

    it "delivers neither created nor started", transaction: false do
      customer
      catalog_plan

      expect do
        ActiveRecord::Base.transaction do
          result
          raise ActiveRecord::Rollback
        end
      end.not_to have_enqueued_job(SendWebhookJob)

      expect(kafka_messages).to be_empty
    end
  end

  context "with invoice custom sections" do
    let(:section) { create(:invoice_custom_section, organization:) }
    let(:params) { super().merge(invoice_custom_section: {invoice_custom_section_ids: [section.id]}) }

    it "attaches the sections to the contract" do
      expect(result).to be_success
      expect(result.contract.selected_invoice_custom_sections).to eq([section])
      expect(result.contract.skip_invoice_custom_sections).to be(false)
    end

    context "when attaching a section violates another unique index" do
      before do
        allow(InvoiceCustomSections::AttachToResourceService).to receive(:call!).and_wrap_original do |original, **arguments|
          original.call(**arguments)
          create(:contract_applied_invoice_custom_section, contract: arguments[:resource], invoice_custom_section: section)
        end
      end

      it "does not hide the database error" do
        expect { result }.to raise_error(ActiveRecord::RecordNotUnique, /index_contracts_invoice_custom_sections_unique/)
      end
    end
  end

  context "when skipping invoice custom sections" do
    let(:params) { super().merge(invoice_custom_section: {skip_invoice_custom_sections: true}) }

    it "flags the contract to skip them" do
      expect(result).to be_success
      expect(result.contract.skip_invoice_custom_sections).to be(true)
      expect(result.contract.applied_invoice_custom_sections).to be_empty
    end
  end

  context "with a section from another organization" do
    let(:section) { create(:invoice_custom_section) }
    let(:params) { super().merge(invoice_custom_section: {invoice_custom_section_ids: [section.id]}) }

    it "does not attach it" do
      expect(result).to be_success
      expect(result.contract.applied_invoice_custom_sections).to be_empty
    end
  end

  context "with tax codes" do
    let(:tax) { create(:tax, organization:) }
    let(:params) { super().merge(tax_codes: [tax.code]) }

    it "gives the contract its own taxes" do
      expect(result).to be_success
      expect(result.contract.reload.taxes).to eq([tax])
    end

    # A new contract has billed nothing yet.
    it "does not look for draft invoices to refresh" do
      invoice_queries = []
      subscriber = ->(*, payload) { invoice_queries << payload[:sql] if payload[:sql].include?('"invoices"') }
      ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") { result }

      expect(result).to be_success
      expect(invoice_queries).to be_empty
      expect(Contracts::FlagDraftInvoicesForRefreshJob).not_to have_been_enqueued
    end

    context "when the tax codes are a string" do
      let(:params) { super().merge(tax_codes: tax.code) }

      it "refuses them and creates nothing" do
        expect { result }.not_to change(Contract, :count)

        expect(result.error.messages).to eq(tax_codes: ["value_is_invalid"])
      end
    end

    context "without a plan" do
      let(:params) { super().except(:plan_code).merge(started_at: 1.month.from_now.iso8601) }

      it "gives the plan-less contract its own taxes" do
        expect(result).to be_success
        expect(result.contract.reload.taxes).to eq([tax])
      end
    end

    context "when a tax code is unknown" do
      let(:params) { super().merge(tax_codes: [tax.code, "unknown"]) }

      it "creates nothing" do
        expect { result }.not_to change { [Contract.count, Contract::AppliedTax.count] }

        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("tax")
      end
    end

    context "when the tax codes are null" do
      let(:params) { super().merge(tax_codes: nil) }

      it "creates the contract without taxes" do
        expect(result).to be_success
        expect(result.contract.taxes).to be_empty
      end
    end
  end

  context "when the plan has a wallet template" do
    let(:plan_wallet) { create(:plan_wallet, organization:, catalog_plan:, code: "ai_credits") }

    before { create(:catalog_wallet_selector, :plan_level, organization:, plan_wallet:) }

    it "creates the contract without a wallet" do
      expect { result }.not_to change(CatalogWallet, :count)
      expect(result).to be_success
    end

    context "when the organization has contract wallets enabled" do
      let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }

      it "gives the contract its own copy of the wallet" do
        expect { result }.to change(CatalogWallet, :count).by(1)

        wallet = result.contract.wallets.sole
        expect(wallet).to have_attributes(code: "ai_credits", customer:)
        expect(wallet.selectors.sole).to have_attributes(selector_type: "fee_type", fee_type: "metered", plan_wallet_id: nil)
      end

      context "when a draft copies two templates" do
        let(:params) { super().merge(status: "draft", started_at: 1.month.from_now.iso8601) }

        before { create(:plan_wallet, organization:, catalog_plan:, code: "support") }

        it "reports each copy with its scope once, even after publication" do
          expect(result).to be_success
          expect do
            Contracts::PublishService.call!(contract: result.contract)
          end.not_to have_enqueued_job(SendWebhookJob).with("contract_wallet.created", any_args)
          perform_enqueued_jobs(only: SendWebhookJob)

          webhooks = organization.webhooks.where(webhook_type: "contract_wallet.created")
          expect(webhooks.pluck(:object_id)).to match_array(result.contract.wallets.ids)
          wallets = webhooks.map { it.payload.fetch("contract_wallet") }
          expect(wallets.map { [it.fetch("code"), it.fetch("scope")] }).to match_array([
            ["ai_credits", [{"type" => "contract", "fee_types" => ["metered"]}]],
            ["support", []]
          ])
        end
      end

      context "when the wallet template has an alert" do
        let(:alert_template) { create(:plan_wallet_alert, organization:, plan_wallet:, code: "low_balance") }

        before { create(:catalog_wallet_alert_threshold, :template, organization:, plan_wallet_alert: alert_template, value: 2_000) }

        it "gives the contract's wallet its own copy of the alert" do
          alert = result.contract.wallets.sole.alerts.sole

          expect(alert).to have_attributes(code: "low_balance", previous_value: nil)
          expect(alert.thresholds.sole.value).to eq(2_000)
        end
      end

      context "when the contract starts in the future" do
        let(:params) { super().merge(started_at: 1.month.from_now.iso8601) }

        it "gives the pending contract its wallet" do
          expect(result.contract).to be_pending
          expect(result.contract.wallets.sole.code).to eq("ai_credits")
        end
      end
    end
  end

  context "without a plan" do
    let(:params) { super().except(:plan_code) }

    it "refuses a contract that would start active without any rate card" do
      expect { result }.not_to change(Contract, :count)
      expect(result.error.messages).to eq(status: ["value_is_mandatory"])
    end

    context "with a past start" do
      let(:params) { super().merge(started_at: 1.month.ago.iso8601) }

      it "refuses it" do
        expect { result }.not_to change(Contract, :count)
        expect(result.error.messages).to eq(status: ["value_is_mandatory"])
      end
    end

    context "with a blank plan code" do
      let(:params) { super().merge(plan_code: "") }

      it "refuses it as when the plan is omitted" do
        expect { result }.not_to change(Contract, :count)
        expect(result.error.messages).to eq(status: ["value_is_mandatory"])
      end
    end

    context "when it starts in the future" do
      let(:params) { super().merge(started_at: 1.month.from_now.iso8601) }

      it "creates a pending plan-less contract with no rate cards" do
        expect { result }.to change(Contract, :count).by(1)

        expect(result.contract).to be_pending
        expect(result.contract.catalog_plan).to be_nil
        expect(result.contract.applied_rate_cards).to be_empty
      end
    end

    context "when created as a draft whose start has passed" do
      let(:params) { super().merge(status: "draft", started_at: 1.month.ago.iso8601) }

      it "creates a plan-less draft with no rate cards" do
        expect { result }.to change(Contract, :count).by(1)

        expect(result.contract).to be_draft
        expect(result.contract.catalog_plan).to be_nil
        expect(result.contract.applied_rate_cards).to be_empty
      end
    end
  end

  describe "sync_from_plan" do
    let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
    let(:plan_tax) { create(:tax, organization:, code: "plan_tax") }
    let(:feature) { create(:feature, organization:) }

    before do
      plan_rate_card = create(:plan_rate_card, organization:, catalog_plan:, rate_card: create(:rate_card, organization:), units: 5)
      create(:rate_phase, organization:, plan_rate_card:, position: 1, rate_override: create(:rate_override, organization:))
      create(:plan_wallet, organization:, catalog_plan:, code: "ai_credits")
      create(:plan_applied_tax, :catalog_plan, organization:, catalog_plan:, tax: plan_tax)
      create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature:)
    end

    [{}, {sync_from_plan: nil}, {sync_from_plan: true}, {sync_from_plan: "true"}].each do |sync_params|
      context "with #{sync_params}" do
        let(:params) { super().merge(sync_params) }

        it "creates a contract that follows its plan, without a copy of its taxes and entitlements" do
          expect(result).to be_success
          expect(result.contract.reload.read_attribute(:sync_from_plan)).to be(true)
          expect(result.contract).to have_attributes(synced_plan: catalog_plan, taxes: [], entitlements: [])
        end
      end
    end

    [false, "false"].each do |sync_from_plan|
      context "with #{sync_from_plan.inspect}" do
        let(:params) { super().merge(sync_from_plan:) }

        it "creates a contract with its own copy of everything the plan has" do
          expect(result).to be_success

          contract = result.contract.reload
          expect(contract).to have_attributes(catalog_plan:, sync_from_plan: false, synced_plan: nil, currency: catalog_plan.currency, taxes: [plan_tax])
          expect(contract.applied_rate_cards.sole.terms.sole.units).to eq(5)
          expect(contract.applied_rate_cards.sole.rate_phases.sole.rate_override).to be_present
          expect(contract.wallets.sole.code).to eq("ai_credits")
          expect(contract.entitlements.sole.feature).to eq(feature)
        end
      end
    end

    context "with false and tax codes" do
      let(:contract_tax) { create(:tax, organization:) }
      let(:params) { super().merge(sync_from_plan: false, tax_codes: [contract_tax.code]) }

      it "gives the contract those taxes instead of the plan's" do
        expect(result.contract.reload.taxes).to eq([contract_tax])
      end

      context "when they are empty" do
        let(:params) { super().merge(tax_codes: []) }

        it "creates the contract without taxes of its own" do
          expect(result).to be_success
          expect(result.contract.reload.taxes).to be_empty
        end
      end

      context "when they are null" do
        let(:params) { super().merge(tax_codes: nil) }

        it "copies the plan's taxes" do
          expect(result.contract.reload.taxes).to eq([plan_tax])
        end
      end
    end

    ["maybe", "", 1, []].each do |sync_from_plan|
      context "with #{sync_from_plan.inspect}" do
        let(:params) { super().merge(sync_from_plan:) }

        it "refuses it and creates nothing" do
          expect { result }.not_to change(Contract, :count)
          expect(result.error.messages).to eq(sync_from_plan: ["value_is_invalid"])
        end
      end
    end

    context "without a plan" do
      let(:params) { super().except(:plan_code).merge(started_at: 1.month.from_now.iso8601) }

      [{}, {sync_from_plan: nil}, {sync_from_plan: false}].each do |sync_params|
        context "with #{sync_params}" do
          let(:params) { super().merge(sync_params) }

          # An older version that later sets a plan doesn't write the column: null then reads as following it.
          it "creates a contract that follows none, and stores no choice" do
            expect(result).to be_success
            expect(result.contract.reload).to have_attributes(sync_from_plan: nil, sync_from_plan?: false)
          end
        end
      end

      context "with true" do
        let(:params) { super().merge(sync_from_plan: true) }

        it "refuses it and creates nothing" do
          expect { result }.not_to change(Contract, :count)
          expect(result.error.messages).to eq(sync_from_plan: ["value_is_invalid"])
        end
      end
    end

    describe "the lock on the plan" do
      {nil => "FOR KEY SHARE", false => "FOR SHARE"}.each do |sync_from_plan, lock|
        context "with #{sync_from_plan.inspect}" do
          let(:params) { super().merge(sync_from_plan:) }

          it "takes it #{lock}" do
            statements = capture_sql { result }

            expect(result).to be_success
            expect(statements).to include(a_string_matching(/FROM "catalog_plans".* #{lock}\z/))
          end
        end
      end
    end
  end

  describe "currency" do
    let(:billing_entity) { create(:billing_entity, organization:, default_currency: "GBP") }
    let(:stored_currency) { result.contract.reload.read_attribute(:currency) }

    context "with a plan" do
      let(:catalog_plan) { create(:catalog_plan, organization:, currency: "USD") }

      it "stores the plan's currency and leaves the customer's" do
        expect(stored_currency).to eq("USD")
        expect(customer.reload.currency).to eq("EUR")
      end

      ["USD", nil].each do |currency|
        context "with #{currency.inspect} as the currency" do
          let(:params) { super().merge(currency:) }

          it "stores the plan's currency" do
            expect(stored_currency).to eq("USD")
          end
        end
      end

      ["EUR", "XXX"].each do |currency|
        context "with #{currency} as the currency" do
          let(:params) { super().merge(currency:) }

          it "refuses it and creates nothing" do
            expect { result }.not_to change(Contract, :count)
            expect(result.error.messages).to eq(currency: ["currency_does_not_match"])
          end
        end
      end

      context "when the customer has no currency" do
        let(:customer) { create(:customer, organization:, currency: nil) }

        it "gives the plan's currency to the customer" do
          expect(stored_currency).to eq("USD")
          expect(customer.reload.currency).to eq("USD")
        end

        context "when the customer got a currency since it was loaded" do
          before do
            allow(Customers::LockService).to receive(:call!).and_wrap_original do |original, **args, &block|
              Customer.find(customer.id).update!(currency: "CAD")
              original.call(**args, &block)
            end
          end

          it "keeps that currency on the customer" do
            expect(stored_currency).to eq("USD")
            expect(customer.reload.currency).to eq("CAD")
          end
        end
      end

      context "when the plan's currency changed since it was loaded" do
        let(:params) { super().merge(currency: "USD") }

        before do
          allow(Customers::LockService).to receive(:call!).and_wrap_original do |original, **args, &block|
            catalog_plan.update!(currency: "CAD")
            original.call(**args, &block)
          end
        end

        it "checks the currency against the locked plan" do
          expect(result.error.messages).to eq(currency: ["currency_does_not_match"])
        end
      end
    end

    context "without a plan" do
      let(:params) { super().except(:plan_code).merge(started_at: 1.month.from_now.iso8601) }

      it "stores the customer's currency" do
        expect(stored_currency).to eq("EUR")
      end

      context "with a currency" do
        let(:params) { super().merge(currency: "USD") }

        it "stores it and leaves the customer's" do
          expect(stored_currency).to eq("USD")
          expect(customer.reload.currency).to eq("EUR")
        end

        context "when the customer has no currency" do
          let(:customer) { create(:customer, organization:, currency: nil) }

          it "gives it to the customer" do
            expect(stored_currency).to eq("USD")
            expect(customer.reload.currency).to eq("USD")
          end
        end
      end

      ["XXX", "usd", "", false].each do |currency|
        context "with #{currency.inspect} as the currency" do
          let(:params) { super().merge(currency:) }

          it "refuses it and creates nothing" do
            expect { result }.not_to change(Contract, :count)
            expect(result.error.messages).to eq(currency: ["value_is_invalid"])
          end
        end
      end

      context "when the customer has no currency" do
        let(:customer) { create(:customer, organization:, billing_entity:, currency: nil) }

        it "stores the default currency of the customer's billing entity on the contract and the customer" do
          expect(stored_currency).to eq("GBP")
          expect(customer.reload.currency).to eq("GBP")
        end

        context "with a null currency" do
          let(:params) { super().merge(currency: nil) }

          it "reads it as omitted" do
            expect(stored_currency).to eq("GBP")
          end
        end

        context "with its own billing entity" do
          let(:other_entity) { create(:billing_entity, organization:, default_currency: "CAD") }
          let(:params) { super().merge(billing_entity_id: other_entity.id) }

          it "stores the default currency of the contract's billing entity" do
            expect(stored_currency).to eq("CAD")
            expect(customer.reload.currency).to eq("CAD")
          end
        end

        context "when the contract is refused" do
          let(:params) { super().merge(tax_codes: ["unknown"]) }

          it "leaves the customer without a currency" do
            expect(result).to be_failure
            expect(customer.reload.currency).to be_nil
          end
        end

        context "when the customer got a currency since it was loaded" do
          before do
            allow(Customers::LockService).to receive(:call!).and_wrap_original do |original, **args, &block|
              customer.update!(currency: "USD")
              original.call(**args, &block)
            end
          end

          it "stores that currency and keeps it on the customer" do
            expect(stored_currency).to eq("USD")
            expect(customer.reload.currency).to eq("USD")
          end
        end
      end
    end
  end

  context "when the contract starts in the future" do
    let(:params) { super().merge(started_at: 1.month.from_now.iso8601) }

    it "creates a pending contract" do
      expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with do |event, record, *extra|
        expect(event).to eq("contract.created")
        expect(record).to eq(result.contract)
        expect(extra).to be_empty
      end
      expect(result).to be_success
      expect(result.contract.status).to eq("pending")
      expect(result.contract.started_at).to be_within(5.seconds).of(1.month.from_now)
      expect(SendWebhookJob).not_to have_been_enqueued.with("contract.started", anything, any_args)
      expect(Utils::ActivityLog).to have_produced("contract.created").with(result.contract).after_commit
      expect(Utils::ActivityLog).not_to have_produced("contract.started").after_commit
    end
  end

  context "when creating a draft" do
    let(:params) { super().merge(status: "draft", started_at:) }
    let(:started_at) { 1.month.ago.iso8601 }
    let(:product) { create(:product, :fixed, organization:) }
    let(:rate_card) { create(:rate_card, organization:, product:, billing_timing: "advance") }

    around { |example| travel_to(Time.utc(2026, 10, 1, 12)) { example.run } }

    before do
      plan_rate_card = create(:plan_rate_card, organization:, catalog_plan:, rate_card:, units: 5)
      create(:rate_phase, organization:, plan_rate_card:, position: 1)
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.zone.parse("2026-01-01"), billing_interval_count: 1, billing_interval_unit: "month")
    end

    it "keeps a draft whose start has passed out of billing, with the plan's cards" do
      expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with("contract.created", anything)
        .and not_change(BillingOperation, :count)

      contract = result.contract
      expect(contract).to be_draft
      expect(contract.applied_rate_cards.sole.rate_card).to eq(rate_card)
      expect(contract.applied_rate_cards.sole.terms.sole.units).to eq(5)
      expect(contract.applied_rate_cards.sole.rate_phases.size).to eq(1)
      expect(contract.applied_rate_cards.sole.next_billing_at).to eq(Time.utc(2026, 9, 1))
      expect(SendWebhookJob).not_to have_been_enqueued.with("contract.started", anything, any_args)
      expect(Utils::ActivityLog).to have_produced("contract.created").with(contract).after_commit
      expect(Utils::ActivityLog).not_to have_produced("contract.started").after_commit
    end

    context "when it starts now" do
      let(:started_at) { Time.current.iso8601 }

      it "keeps the draft out of billing" do
        expect { result }.not_to change(BillingOperation, :count)
        expect(result.contract).to be_draft
      end
    end

    context "when it starts in the future" do
      let(:started_at) { 1.month.from_now.iso8601 }

      it "keeps a draft rather than a pending contract" do
        expect(result.contract).to be_draft
      end
    end

    context "when an active contract already uses the external id" do
      before { create(:contract, organization:, customer:, external_id: "contract-1") }

      it "returns a validation failure, as the per-status unique index would not catch it" do
        expect { result }.not_to change(Contract, :count)
        expect(result.error.messages).to eq(external_id: ["value_already_exists"])
      end
    end

    context "without a start date" do
      let(:started_at) { nil }

      it "requires one, as a draft would otherwise bill from its creation once published" do
        expect { result }.not_to change(Contract, :count)
        expect(result.error.messages).to eq(started_at: ["value_is_mandatory"])
      end
    end
  end

  context "with a null status" do
    let(:params) { super().merge(status: nil) }

    it "creates the contract as when the status is omitted" do
      expect(result.contract).to be_active
    end
  end

  %w[pending active terminated canceled].each do |status|
    context "with the #{status} status" do
      let(:params) { super().merge(status:) }

      it "refuses it, as only a draft is chosen by the caller" do
        expect { result }.not_to change(Contract, :count)
        expect(result.error.messages).to eq(status: ["value_is_invalid"])
      end
    end
  end

  context "with explicit dates" do
    let(:params) do
      super().merge(
        started_at: "2026-10-01T00:00:00Z",
        ended_at: "2027-09-30T23:59:59Z",
        billing_anchor_date: "2026-10-15"
      )
    end

    it "stores the validity window and the anchor" do
      contract = result.contract

      expect(contract.started_at).to eq(Time.zone.parse("2026-10-01"))
      expect(contract.ended_at).to eq(Time.zone.parse("2027-09-30T23:59:59Z"))
      expect(contract.billing_anchor_date).to eq(Date.new(2026, 10, 15))
    end
  end

  context "with naive datetimes and a customer timezone" do
    let(:customer) { create(:customer, organization:, timezone: "America/Los_Angeles") }
    let(:params) { super().merge(started_at: "2026-10-01T00:00:00", ended_at: "2027-10-01T00:00:00") }

    it "reads the customer's wall clock, not the application's" do
      rate_card = create(:rate_card, organization:)
      create(:plan_rate_card, organization:, catalog_plan:, rate_card:)

      contract = result.contract
      expect(contract.started_at).to eq(Time.zone.parse("2026-10-01T07:00:00Z"))
      expect(contract.ended_at).to eq(Time.zone.parse("2027-10-01T07:00:00Z"))
      expect(contract.applied_rate_cards.sole.effective_date).to eq(Date.new(2026, 10, 1))
    end
  end

  context "with a malformed date" do
    let(:params) { super().merge(billing_anchor_date: "hello") }

    it "returns a validation failure instead of silently dropping it" do
      expect(result).not_to be_success
      expect(result.error.messages[:billing_anchor_date]).to eq(["value_is_invalid"])
    end
  end

  context "when ended_at is before started_at" do
    let(:params) { super().merge(started_at: 2.months.from_now.iso8601, ended_at: 1.month.from_now.iso8601) }

    it "returns a validation failure" do
      expect(result).not_to be_success
      expect(result.error.messages[:ended_at]).to eq(["must_be_after_started_at"])
    end
  end

  context "when the window already closed" do
    let(:params) { super().merge(started_at: 2.months.ago.iso8601, ended_at: 1.month.ago.iso8601) }

    it "rejects the already-ended contract" do
      expect(result).not_to be_success
      expect(result.error.messages[:ended_at]).to eq(["already_ended"])
    end
  end

  context "when the customer does not exist" do
    let(:params) { super().merge(external_customer_id: "unknown") }

    it "returns a not found failure" do
      expect(result).not_to be_success
      expect(result.error.resource).to eq("customer")
    end
  end

  context "when the plan does not exist" do
    let(:params) { super().merge(plan_code: "unknown") }

    it "returns a not found failure" do
      expect(result).not_to be_success
      expect(result.error.resource).to eq("plan")
    end
  end

  context "when the plan is being deleted", transaction: false do
    let(:locked) { Queue.new }
    let(:release) { Queue.new }

    after { release << true }

    def hold_plan_deletion(catalog_plan_id)
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ActiveRecord::Base.transaction do
            CatalogPlans::DestroyService.call!(catalog_plan: CatalogPlan.find(catalog_plan_id))
            locked << true
            release.pop
          end
        end
      end
    end

    before { customer }

    it "waits for the deletion, then returns a not found failure" do
      holder = hold_plan_deletion(catalog_plan.id)
      locked.pop

      creator = Thread.new { ActiveRecord::Base.connection_pool.with_connection { result } }
      expect(creator.join(0.5)).to be_nil

      release << true
      holder.join
      creator.join
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(result.error.resource).to eq("plan")
      expect(Contract.count).to eq(0)
    end
  end

  context "when a live contract already uses the external id" do
    before { create(:contract, :pending, organization:, customer:, external_id: "contract-1") }

    it "returns a validation failure" do
      expect(result).not_to be_success
      expect(result.error.messages[:external_id]).to eq(["value_already_exists"])
    end

    context "when only the database catches the duplicate" do
      let(:live_contracts) { organization.contracts.where(status: Contract::LIVE_STATUSES, external_id: params[:external_id]) }

      before do
        allow(organization.contracts).to receive(:where)
          .with(status: Contract::LIVE_STATUSES, external_id: params[:external_id]).and_return(live_contracts)
        allow(live_contracts).to receive(:exists?).and_return(false)
      end

      it "returns the same validation error instead of raising" do
        expect { result }.not_to change(Contract, :count)
        expect(result.error.messages).to eq(external_id: ["value_already_exists"])
      end
    end
  end

  context "when a draft contract already uses the external id" do
    before { create(:contract, :draft, organization:, customer:, external_id: "contract-1") }

    it "returns a validation failure" do
      expect(result).not_to be_success
      expect(result.error.messages[:external_id]).to eq(["value_already_exists"])
    end
  end

  context "when a terminated contract used the external id" do
    before { create(:contract, :terminated, organization:, customer:, external_id: "contract-1") }

    it "creates the new contract" do
      expect(result).to be_success
    end
  end

  context "without an external_id" do
    let(:params) { super().merge(external_id: nil) }

    it "returns a validation failure" do
      expect(result).not_to be_success
      expect(result.error.messages[:external_id]).to be_present
    end
  end

  context "without a code" do
    let(:params) { super().except(:code) }

    it "requires a user-provided code without generating one" do
      expect { result }.not_to change(Contract, :count)
      expect(result.error.messages[:code]).to eq(["value_is_mandatory"])
    end
  end

  context "when a historical contract already uses the external id and code" do
    before { create(:contract, :terminated, organization:, customer:, external_id: "contract-1", code: "initial") }

    it "returns a validation error without creating a contract" do
      expect { result }.not_to change(Contract, :count)
      expect(result.error.messages[:code]).to eq(["value_already_exist"])
    end

    context "when only the database catches the duplicate" do
      let(:uniqueness_validator) { Contract.validators_on(:code).find { |validator| validator.kind == :uniqueness } }

      before { allow(uniqueness_validator).to receive(:validate_each) }

      it "returns the same validation error instead of raising" do
        expect { result }.not_to change(Contract, :count)
        expect(result.error.messages[:code]).to eq(["value_already_exist"])
      end
    end
  end

  context "with billing, invoicing and payment settings" do
    let(:billing_entity) { create(:billing_entity, organization:) }
    let(:payment_method) { create(:payment_method, customer:) }
    let(:params) do
      {
        external_customer_id: customer.external_id,
        external_id: "contract-1",
        code: "initial",
        plan_code: catalog_plan.code,
        billing_entity_id: billing_entity.id,
        consolidate_invoice: false,
        purchase_order_number: "PO-42",
        payment_method: {payment_method_id: payment_method.id, payment_method_type: "provider"}
      }
    end

    it "stores the settings on the contract" do
      expect(result.contract).to have_attributes(
        billing_entity:,
        consolidate_invoice: false,
        purchase_order_number: "PO-42",
        payment_method:,
        payment_method_type: "provider"
      )
    end

    context "when a manual type is paired with a concrete payment method" do
      before { params[:payment_method] = {payment_method_id: payment_method.id, payment_method_type: "manual"} }

      it "rejects the contradictory combination" do
        expect(result).not_to be_success
        expect(result.error.messages[:payment_method]).to eq(["invalid_payment_method"])
      end
    end

    context "when the billing entity id is unknown" do
      before { params[:billing_entity_id] = "00000000-0000-0000-0000-000000000000" }

      it "returns a not found failure" do
        expect(result).not_to be_success
        expect(result.error.resource).to eq("billing_entity")
      end
    end

    context "when the payment method belongs to another customer" do
      let(:other_payment_method) { create(:payment_method, customer: create(:customer, organization:)) }

      before { params[:payment_method] = {payment_method_id: other_payment_method.id} }

      it "returns a not found failure, scoped to the contract's customer" do
        expect(result).not_to be_success
        expect(result.error.resource).to eq("payment_method")
      end
    end
  end

  context "with connections" do
    let(:organization) { create(:organization, feature_flags: %w[product_catalog multi_connection]) }
    let(:stripe_connection) { create(:stripe_customer, customer:, code: "stripe_us") }
    let(:params) { super().merge(connections: {payment: {code: "stripe_us"}, tax: {behavior: "skip"}}) }

    before { stripe_connection }

    it "stores the overrides on the contract" do
      expect(result).to be_success
      expect(result.contract.billing_object_connections.order(:category).map { it.slice(:category, :behavior, :payment_provider_customer_id) }).to eq(
        [
          {"category" => "payment", "behavior" => "specific", "payment_provider_customer_id" => stripe_connection.id},
          {"category" => "tax", "behavior" => "skip", "payment_provider_customer_id" => nil}
        ]
      )
    end

    context "when the code matches no connection of the customer" do
      let(:params) { super().merge(connections: {payment: {code: "unknown"}}) }

      it "fails with connection_not_found and creates no contract" do
        expect { result }.not_to change(Contract, :count)
        expect(result.error.messages[:connections]).to eq(["connection_not_found"])
      end
    end

    context "when the choice is malformed" do
      let(:params) { super().merge(connections: {payment: {code: "stripe_us", behavior: "skip"}}) }

      it "fails with invalid_connection_choice and creates no contract" do
        expect { result }.not_to change(Contract, :count)
        expect(result.error.messages[:connections]).to eq(["invalid_connection_choice"])
      end
    end

    context "when the multi_connection flag is disabled" do
      let(:organization) { create(:organization, feature_flags: ["product_catalog"]) }

      it "refuses the contract" do
        expect { result }.not_to change(Contract, :count)
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
      end
    end
  end

  context "when the optional settings are omitted" do
    it "keeps the column defaults and inherits the billing entity" do
      expect(result.contract).to have_attributes(
        consolidate_invoice: true,
        payment_method_type: "provider",
        billing_entity: nil
      )
    end
  end
end
