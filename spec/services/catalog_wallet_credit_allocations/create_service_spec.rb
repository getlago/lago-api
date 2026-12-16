# frozen_string_literal: true

require "rails_helper"

describe CatalogWalletCreditAllocations::CreateService do
  subject(:result) { described_class.call(catalog_wallet:, params:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:, currency: "USD") }
  let_it_be(:product) { create(:product, organization:, code: "api_calls") }

  let(:contract) { create(:contract, organization:, customer:) }
  let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, contract:, currency: "USD") }
  let(:rate_card) { create(:rate_card, organization:, product:) }
  let(:rate_starts_at) { Time.current.beginning_of_day }
  let(:card_dates) { {effective_date: Date.current} }

  let(:billing_cycle_params) do
    {code: "monthly_credits", trigger: "billing_cycle", product_code: "api_calls", credit_amount: "100", priority: 10, billing_cycles: nil}
  end
  let(:ongoing_balance_params) do
    {
      code: "top_up",
      trigger: "ongoing_balance",
      product_code: nil,
      product_filter_code: nil,
      billing_cycles: nil,
      credit_amount: "50",
      threshold_credits: "0",
      purchase_amount_cents: 0,
      invoice_requires_successful_payment: false,
      priority: 1
    }
  end
  let(:params) { billing_cycle_params }

  before do
    create(:rate_card_rate, organization:, rate_card:, effective_from: rate_starts_at, billing_interval_unit: "month")
    create(:contract_rate_card, organization:, contract:, rate_card:, **card_dates)
    allow(Utils::ActivityLog).to receive(:produce).and_call_original
  end

  it "creates the billing_cycle credit allocation" do
    expect(result).to be_success
    expect(result.credit_allocation).to be_persisted
    expect(result.credit_allocation.reload).to have_attributes(
      organization:,
      catalog_wallet:,
      code: "monthly_credits",
      trigger: "billing_cycle",
      product:,
      product_filter: nil,
      credit_amount_cents: 10_000,
      priority: 10,
      billing_cycles: nil,
      threshold_amount_cents: nil,
      purchase_amount_cents: nil,
      invoice_requires_successful_payment: nil
    )
  end

  it "enqueues no job" do
    expect { result }.not_to have_enqueued_job
  end

  it "logs the creation" do
    result

    expect(Utils::ActivityLog).to have_received(:produce)
      .with(result.credit_allocation, "contract_wallet_credit_allocation.created", after_commit: true)
  end

  it "locks the contract, then the wallet" do
    statements = capture_sql { result }

    contract_lock = statements.index { it.match?(/FROM "contracts".*FOR SHARE/) }
    wallet_lock = statements.index { it.match?(/FROM "catalog_wallets".*FOR NO KEY UPDATE/) }
    expect(contract_lock).to be < wallet_lock
  end

  it "checks the pricing under the contract lock" do
    statements = capture_sql { result }

    lock_index = statements.index { it.match?(/FROM "contracts".*FOR SHARE/) }
    pricing_index = statements.index { it.match?(/FROM "contract_rate_cards"/) }

    expect(lock_index).to be < pricing_index
  end

  context "when events are off" do
    subject(:result) { described_class.call(catalog_wallet:, params:, emit_events: false) }

    it "creates the credit allocation without logging it" do
      expect(result).to be_success
      expect(result.credit_allocation).to be_persisted
      expect(Utils::ActivityLog).not_to have_received(:produce)
    end

    it "enqueues no job" do
      expect { result }.not_to have_enqueued_job
    end
  end

  context "with a product filter credit allocation" do
    let(:product_filter) { create(:product_filter, organization:, product:, code: "premium_model") }
    let(:rate_card) { create(:rate_card, organization:, product:, product_filter:) }
    let(:params) { billing_cycle_params.merge(product_filter_code: "premium_model") }

    it "creates it on the filter only" do
      expect(result).to be_success
      expect(catalog_wallet.credit_allocations.sole).to have_attributes(
        product_id: nil,
        product_filter_id: product_filter.id,
        product_code: "api_calls",
        product_filter_code: "premium_model"
      )
    end
  end

  context "with an ongoing_balance credit allocation" do
    let(:params) { ongoing_balance_params }

    it "creates it" do
      expect(result).to be_success
      expect(result.credit_allocation.reload).to have_attributes(
        trigger: "ongoing_balance",
        product: nil,
        billing_cycles: nil,
        credit_amount_cents: 5_000,
        threshold_amount_cents: 0,
        purchase_amount_cents: 0,
        invoice_requires_successful_payment: false,
        priority: 1
      )
    end

    it "enqueues no job" do
      expect { result }.not_to have_enqueued_job
    end
  end

  context "with a monthly rate card started in January" do
    let(:contract) { create(:contract, organization:, customer:, started_at: Time.utc(2026, 1, 1)) }
    let(:rate_starts_at) { Time.utc(2026, 1, 1) }
    let(:card_dates) { {effective_date: Date.new(2026, 1, 1), billing_anchor_date: Date.new(2026, 1, 1)} }

    around { |example| travel_to(Time.utc(2026, 3, 15)) { example.run } }

    it "sets no grant date" do
      expect(result).to be_success
      expect(result.credit_allocation.reload.next_grant_at).to be_nil
    end

    context "when catalog wallets are enabled" do
      let(:organization) { create(:organization, feature_flags: %w[catalog_wallets]) }
      let(:customer) { create(:customer, organization:, currency: "USD") }
      let(:product) { create(:product, organization:, code: "api_calls") }

      it "dates the first grant at the next cycle start" do
        expect(result).to be_success
        expect(result.credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 4, 1))
      end

      context "when the contract is pending" do
        let(:contract) { create(:contract, :pending, organization:, customer:, started_at: Time.utc(2026, 4, 1)) }

        it "leaves the grant date to the activation" do
          expect(result).to be_success
          expect(result.credit_allocation.reload.next_grant_at).to be_nil
        end
      end

      context "with an ongoing_balance credit allocation" do
        let(:params) { ongoing_balance_params }

        it "sets no grant date" do
          expect(result).to be_success
          expect(result.credit_allocation.reload.next_grant_at).to be_nil
        end
      end

      context "when the grant date cannot be computed" do
        let(:failure) { BaseService::Result.new.service_failure!(code: "invalid_billing_schedule", message: "invalid") }

        before do
          allow(CatalogWalletCreditAllocations::RecomputeNextGrantAtService).to receive(:call!).and_raise(failure.error)
        end

        it "fails and writes nothing" do
          expect { result }.not_to change(CatalogWalletCreditAllocation, :count)

          expect(result).not_to be_success
          expect(result.error.code).to eq("invalid_billing_schedule")
          expect(Utils::ActivityLog).not_to have_received(:produce)
        end
      end
    end
  end

  context "with an invalid request" do
    let(:params) { billing_cycle_params.except(:credit_amount) }

    it "fails on the request field and writes nothing" do
      expect { result }.not_to change(CatalogWalletCreditAllocation, :count)

      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ValidationFailure)
      expect(result.error.messages).to eq({credit_amount: ["value_is_mandatory"]})
      expect(Utils::ActivityLog).not_to have_received(:produce)
    end
  end

  context "with a priority above the lowest" do
    let(:params) { billing_cycle_params.merge(priority: 51) }

    it "fails on priority and writes nothing" do
      expect { result }.not_to change(CatalogWalletCreditAllocation, :count)

      expect(result).not_to be_success
      expect(result.error.messages).to eq({priority: ["value_is_invalid"]})
    end
  end

  context "with zero billing cycles" do
    let(:params) { billing_cycle_params.merge(billing_cycles: 0) }

    it "fails on billing_cycles and writes nothing" do
      expect { result }.not_to change(CatalogWalletCreditAllocation, :count)

      expect(result).not_to be_success
      expect(result.error.messages).to eq({billing_cycles: ["value_is_out_of_range"]})
    end
  end

  context "when the model refuses a column the request names otherwise" do
    let(:validation) do
      CatalogWalletCreditAllocations::ValidateParamsService::Result.new.tap do |validation|
        validation.attributes = {
          code: "top_up",
          trigger: "ongoing_balance",
          priority: 1,
          credit_amount_cents: 0,
          threshold_amount_cents: -1,
          purchase_amount_cents: 0,
          invoice_requires_successful_payment: false,
          product_id: product.id
        }
      end
    end

    before { allow(CatalogWalletCreditAllocations::ValidateParamsService).to receive(:call).and_return(validation) }

    it "fails on the request field names" do
      expect(result).not_to be_success
      expect(result.error.messages).to eq(
        credit_amount: ["value_is_out_of_range"],
        threshold_credits: ["value_is_out_of_range"],
        product_code: ["value_must_be_blank"]
      )
    end
  end

  context "when the model refuses a billing_cycle credit allocation without a source" do
    let(:validation) do
      CatalogWalletCreditAllocations::ValidateParamsService::Result.new.tap do |validation|
        validation.attributes = {
          code: "monthly_credits",
          trigger: "billing_cycle",
          priority: 1,
          credit_amount_cents: 100,
          product_id: product.id,
          product_filter_id: create(:product_filter, organization:, product:).id
        }
      end
    end

    before { allow(CatalogWalletCreditAllocations::ValidateParamsService).to receive(:call).and_return(validation) }

    it "keeps the error on base" do
      expect(result).not_to be_success
      expect(result.error.messages).to eq({base: ["exactly_one_source_required"]})
    end
  end

  context "when the model refuses a product filter on an ongoing_balance credit allocation" do
    let(:validation) do
      CatalogWalletCreditAllocations::ValidateParamsService::Result.new.tap do |validation|
        validation.attributes = {
          code: "top_up",
          trigger: "ongoing_balance",
          priority: 1,
          credit_amount_cents: 100,
          threshold_amount_cents: 0,
          purchase_amount_cents: 0,
          invoice_requires_successful_payment: false,
          product_filter_id: create(:product_filter, organization:, product:).id
        }
      end
    end

    before { allow(CatalogWalletCreditAllocations::ValidateParamsService).to receive(:call).and_return(validation) }

    it "fails on product_filter_code" do
      expect(result).not_to be_success
      expect(result.error.messages).to eq({product_filter_code: ["value_must_be_blank"]})
    end
  end

  context "when the wallet has a kept credit allocation with that code" do
    before { create(:catalog_wallet_credit_allocation, :ongoing_balance, organization:, catalog_wallet:, code: "monthly_credits") }

    it "fails on the code and writes nothing" do
      expect { result }.not_to change(CatalogWalletCreditAllocation, :count)

      expect(result).not_to be_success
      expect(result.error.messages).to eq({code: ["value_already_exist"]})
    end

    context "when a concurrent request wrote it after the uniqueness check" do
      let(:uniqueness_check) { CatalogWalletCreditAllocation.validators_on(:code).grep(ActiveRecord::Validations::UniquenessValidator).sole }

      before { allow(uniqueness_check).to receive(:validate_each) }

      it "fails on the code and writes nothing" do
        expect { result }.not_to change(CatalogWalletCreditAllocation, :count)

        expect(result).not_to be_success
        expect(result.error.messages).to eq({code: ["value_already_exist"]})
      end
    end
  end

  context "when the wallet has a deleted credit allocation with that code" do
    before { create(:catalog_wallet_credit_allocation, organization:, catalog_wallet:, product:, code: "monthly_credits", deleted_at: Time.current) }

    it "creates the credit allocation" do
      expect(result).to be_success
      expect(result.credit_allocation.code).to eq("monthly_credits")
    end
  end

  context "when another wallet has a credit allocation with that code" do
    before { create(:catalog_wallet_credit_allocation, organization:, product:, code: "monthly_credits") }

    it "creates the credit allocation" do
      expect(result).to be_success
    end
  end

  context "when the wallet has a kept ongoing_balance credit allocation" do
    let(:params) { ongoing_balance_params }

    before { create(:catalog_wallet_credit_allocation, :ongoing_balance, organization:, catalog_wallet:, code: "first_top_up") }

    it "fails on the trigger and writes nothing" do
      expect { result }.not_to change(CatalogWalletCreditAllocation, :count)

      expect(result).not_to be_success
      expect(result.error.messages).to eq({trigger: ["value_already_exist"]})
    end
  end

  context "when the wallet has a deleted ongoing_balance credit allocation" do
    let(:params) { ongoing_balance_params }

    before { create(:catalog_wallet_credit_allocation, :ongoing_balance, organization:, catalog_wallet:, code: "first_top_up", deleted_at: Time.current) }

    it "creates the credit allocation" do
      expect(result).to be_success
    end
  end

  %i[draft pending].each do |status|
    context "when the contract is #{status}" do
      let(:contract) { create(:contract, status, organization:, customer:) }

      it "creates the credit allocation" do
        expect(result).to be_success
      end
    end
  end

  context "when the contract was terminated before the lock" do
    before { Contracts::TerminateService.call!(contract: Contract.find(contract.id)) }

    it "refuses the write and creates nothing" do
      expect { result }.not_to change(CatalogWalletCreditAllocation, :count)

      expect(result).not_to be_success
      expect(result.error.code).to eq("contract_not_live")
    end
  end

  context "when the wallet was deleted before the lock" do
    before { CatalogWallet.find(catalog_wallet.id).discard! }

    it "fails and writes nothing" do
      expect { result }.not_to change(CatalogWalletCreditAllocation, :count)

      expect(result).not_to be_success
      expect(result.error.error_code).to eq("contract_wallet_not_found")
    end
  end

  %i[terminated canceled].each do |status|
    context "when the contract is #{status}" do
      let(:contract) { create(:contract, status, organization:, customer:) }

      it "refuses the write and creates nothing" do
        expect { result }.not_to change(CatalogWalletCreditAllocation, :count)

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("contract_not_live")
        expect(Utils::ActivityLog).not_to have_received(:produce)
      end
    end
  end

  context "when the wallet has ended" do
    let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, contract:, currency: "USD", terminated_at: Time.current) }

    it "refuses the write and creates nothing" do
      expect { result }.not_to change(CatalogWalletCreditAllocation, :count)

      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ForbiddenFailure)
      expect(result.error.code).to eq("wallet_terminated")
    end

    context "with an invalid request" do
      let(:params) { billing_cycle_params.except(:credit_amount) }

      it "refuses the write before validating the request" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("wallet_terminated")
      end
    end
  end

  context "when the wallet is deleted" do
    let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, contract:, currency: "USD", deleted_at: Time.current) }

    it "fails and writes nothing" do
      expect { result }.not_to change(CatalogWalletCreditAllocation, :count)

      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(result.error.error_code).to eq("contract_wallet_not_found")
    end
  end

  context "with a plan wallet" do
    subject(:result) { described_class.call(plan_wallet:, params:) }

    let(:catalog_plan) { create(:catalog_plan, organization:, currency: "USD") }
    let(:plan_wallet) { create(:plan_wallet, organization:, catalog_plan:) }
    let(:plan_rate_card) { create(:plan_rate_card, organization:, catalog_plan:, rate_card:) }

    before { plan_rate_card }

    it "creates the billing_cycle credit allocation" do
      expect(result).to be_success
      expect(result.credit_allocation).to be_a(PlanWalletCreditAllocation)
      expect(result.credit_allocation.reload).to have_attributes(
        organization:,
        plan_wallet:,
        code: "monthly_credits",
        trigger: "billing_cycle",
        product:,
        product_filter: nil,
        credit_amount_cents: 10_000,
        priority: 10,
        billing_cycles: nil
      )
    end

    it "logs the creation" do
      result

      expect(Utils::ActivityLog).to have_received(:produce)
        .with(result.credit_allocation, "plan_wallet_credit_allocation.created", after_commit: true)
    end

    it "enqueues no job" do
      expect { result }.not_to have_enqueued_job
    end

    it "locks the plan wallet" do
      statements = capture_sql { result }

      expect(statements).to include(a_string_matching(/FROM "plan_wallets".*FOR UPDATE/))
    end

    it "checks the pricing under a share lock on the plan rate cards" do
      statements = capture_sql { result }

      expect(statements).to include(a_string_matching(/FROM "plan_rate_cards".*FOR SHARE OF plan_rate_cards/))
    end

    context "when catalog wallets are enabled" do
      let(:organization) { create(:organization, feature_flags: %w[catalog_wallets]) }
      let(:customer) { create(:customer, organization:, currency: "USD") }
      let(:product) { create(:product, organization:, code: "api_calls") }

      it "creates the billing_cycle credit allocation, which has no grant date" do
        expect(result).to be_success
        expect(result.credit_allocation).to be_persisted
      end
    end

    context "when events are off" do
      subject(:result) { described_class.call(plan_wallet:, params:, emit_events: false) }

      it "creates the credit allocation without logging it" do
        expect(result).to be_success
        expect(result.credit_allocation).to be_persisted
        expect(Utils::ActivityLog).not_to have_received(:produce)
      end
    end

    context "with an ongoing_balance credit allocation" do
      let(:params) { ongoing_balance_params }

      it "creates it" do
        expect(result).to be_success
        expect(result.credit_allocation.reload).to have_attributes(
          trigger: "ongoing_balance",
          credit_amount_cents: 5_000,
          threshold_amount_cents: 0,
          purchase_amount_cents: 0,
          invoice_requires_successful_payment: false
        )
      end
    end

    context "with a product priced only on another plan" do
      let(:plan_rate_card) { create(:plan_rate_card, organization:, rate_card:) }

      it "fails on product_code and writes nothing" do
        expect { result }.not_to change(PlanWalletCreditAllocation, :count)

        expect(result).not_to be_success
        expect(result.error.messages).to eq({product_code: ["product_not_priced"]})
        expect(Utils::ActivityLog).not_to have_received(:produce)
      end
    end

    context "when the wallet has a kept credit allocation with that code" do
      before { create(:plan_wallet_credit_allocation, :ongoing_balance, organization:, plan_wallet:, code: "monthly_credits") }

      it "fails on the code and writes nothing" do
        expect { result }.not_to change(PlanWalletCreditAllocation, :count)

        expect(result).not_to be_success
        expect(result.error.messages).to eq({code: ["value_already_exist"]})
      end

      context "when a concurrent request wrote it after the uniqueness check" do
        let(:uniqueness_check) { PlanWalletCreditAllocation.validators_on(:code).grep(ActiveRecord::Validations::UniquenessValidator).sole }

        before { allow(uniqueness_check).to receive(:validate_each) }

        it "fails on the code through the unique index and writes nothing" do
          expect { result }.not_to change(PlanWalletCreditAllocation, :count)

          expect(result).not_to be_success
          expect(result.error.messages).to eq({code: ["value_already_exist"]})
        end
      end
    end

    context "when the wallet has a kept ongoing_balance credit allocation" do
      let(:params) { ongoing_balance_params }

      before { create(:plan_wallet_credit_allocation, :ongoing_balance, organization:, plan_wallet:, code: "first_top_up") }

      it "fails on the trigger and writes nothing" do
        expect { result }.not_to change(PlanWalletCreditAllocation, :count)

        expect(result).not_to be_success
        expect(result.error.messages).to eq({trigger: ["value_already_exist"]})
      end
    end

    context "when the plan has a live contract" do
      before { create(:contract, organization:, customer:, catalog_plan:) }

      it "creates the credit allocation" do
        expect(result).to be_success
      end
    end

    context "when the wallet is deleted" do
      let(:plan_wallet) { create(:plan_wallet, organization:, catalog_plan:, deleted_at: Time.current) }

      it "fails and writes nothing" do
        expect { result }.not_to change(PlanWalletCreditAllocation, :count)

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.error_code).to eq("plan_wallet_not_found")
        expect(Utils::ActivityLog).not_to have_received(:produce)
      end
    end

    context "without a wallet" do
      let(:plan_wallet) { nil }

      before { allow(CatalogWalletCreditAllocations::ValidateParamsService).to receive(:call) }

      it "fails without validating the request" do
        expect(result).not_to be_success
        expect(result.error.error_code).to eq("wallet_not_found")
        expect(CatalogWalletCreditAllocations::ValidateParamsService).not_to have_received(:call)
      end
    end
  end

  context "without a wallet" do
    let(:catalog_wallet) { nil }

    before { allow(CatalogWalletCreditAllocations::ValidateParamsService).to receive(:call) }

    it "fails without validating the request" do
      expect(result).not_to be_success
      expect(result.error.error_code).to eq("wallet_not_found")
      expect(CatalogWalletCreditAllocations::ValidateParamsService).not_to have_received(:call)
    end
  end
end
