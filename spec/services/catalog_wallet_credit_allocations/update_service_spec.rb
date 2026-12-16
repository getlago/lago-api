# frozen_string_literal: true

require "rails_helper"

describe CatalogWalletCreditAllocations::UpdateService do
  subject(:result) { described_class.call(credit_allocation:, params:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:, currency: "USD") }
  let_it_be(:product) { create(:product, organization:, code: "api_calls") }

  let(:contract) { create(:contract, organization:, customer:) }
  let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, contract:, currency: "USD") }
  let(:credit_allocation) do
    create(:catalog_wallet_credit_allocation, organization:, catalog_wallet:, product:, code: "monthly_credits",
      credit_amount_cents: 10_000, priority: 10, billing_cycles: 3)
  end
  let(:params) { {credit_amount: "250.5"} }

  before { allow(Utils::ActivityLog).to receive(:produce).and_call_original }

  it "edits the credit allocation in place" do
    allocation_id = credit_allocation.id

    expect(result).to be_success
    expect(result.credit_allocation.id).to eq(allocation_id)
    expect(CatalogWalletCreditAllocation.find(allocation_id).credit_amount_cents).to eq(25_050)
  end

  it "keeps the fields it was not sent" do
    expect(result).to be_success
    expect(credit_allocation.reload).to have_attributes(
      code: "monthly_credits",
      trigger: "billing_cycle",
      product:,
      product_filter: nil,
      priority: 10,
      billing_cycles: 3
    )
  end

  it "enqueues no job" do
    expect { result }.not_to have_enqueued_job
  end

  it "logs the update" do
    result

    expect(Utils::ActivityLog).to have_received(:produce)
      .with(credit_allocation, "contract_wallet_credit_allocation.updated", after_commit: true)
  end

  it "locks the contract, the wallet and the credit allocation" do
    statements = capture_sql { result }

    expect(statements).to include(
      a_string_matching(/FROM "contracts".*FOR SHARE/),
      a_string_matching(/FROM "catalog_wallets".*FOR NO KEY UPDATE/),
      a_string_matching(/FROM "catalog_wallet_credit_allocations".*FOR UPDATE/)
    )
  end

  context "with billing cycles below the grants made" do
    let(:params) { {billing_cycles: 1} }

    before do
      [2.months.ago, 1.month.ago].each do |cycle|
        create(:catalog_wallet_transaction, :billing_cycle_grant, organization:, catalog_wallet:, credit_allocation:,
          source_cycle_started_at: cycle.beginning_of_month)
      end
    end

    it "accepts them" do
      expect(result).to be_success
      expect(credit_allocation.reload.billing_cycles).to eq(1)
    end
  end

  context "with billing cycles set to null" do
    let(:params) { {billing_cycles: nil} }

    it "makes the credit allocation unlimited" do
      expect(result).to be_success
      expect(credit_allocation.reload.billing_cycles).to be_nil
    end
  end

  context "with a rate on the rate card" do
    let(:contract) { create(:contract, organization:, customer:, started_at: Time.utc(2026, 1, 1)) }
    let(:rate_card) { create(:rate_card, organization:, product:) }
    let(:billing_cycles) { 2 }
    let(:next_grant_at) { Time.utc(2026, 4, 1) }
    let(:credit_allocation) do
      create(:catalog_wallet_credit_allocation, organization:, catalog_wallet:, product:, code: "monthly_credits",
        billing_cycles:, next_grant_at:)
    end
    let(:params) { {billing_cycles: 4} }

    around { |example| travel_to(Time.utc(2026, 4, 1, 0, 5)) { example.run } }

    before do
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 1, 1),
        billing_interval_count: 1, billing_interval_unit: "month")
      create(:contract_rate_card, organization:, contract:, rate_card:,
        effective_date: Date.new(2026, 1, 1), billing_anchor_date: Date.new(2026, 1, 1))
      [Time.utc(2026, 1, 1), Time.utc(2026, 2, 1)].each do |source_cycle_started_at|
        create(:catalog_wallet_transaction, :billing_cycle_grant, organization:, catalog_wallet:, credit_allocation:,
          source_cycle_started_at:)
      end
    end

    it "keeps the grant date" do
      expect(result).to be_success
      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 4, 1))
    end

    context "when catalog wallets are enabled" do
      let(:organization) { create(:organization, feature_flags: %w[catalog_wallets]) }
      let(:customer) { create(:customer, organization:, currency: "USD") }
      let(:product) { create(:product, organization:, code: "api_calls") }

      it "resumes at the next cycle start after the limit was reached" do
        expect(result).to be_success
        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 5, 1))
      end

      context "with the limit removed" do
        let(:params) { {billing_cycles: nil} }

        it "resumes at the next cycle start after the limit was reached" do
          expect(result).to be_success
          expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 5, 1))
        end
      end

      context "with billing cycles left" do
        let(:billing_cycles) { 3 }

        it "keeps the date of the due grant" do
          expect(result).to be_success
          expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 4, 1))
        end

        context "with the limit lowered to the grants made" do
          let(:params) { {billing_cycles: 2} }

          it "passes the due grant" do
            expect(result).to be_success
            expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 5, 1))
          end
        end

        context "without a grant date" do
          let(:next_grant_at) { nil }

          it "starts at the next cycle start" do
            expect(result).to be_success
            expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 5, 1))
          end
        end
      end

      context "with another field" do
        let(:params) { {priority: 20} }

        it "keeps the grant date" do
          expect(result).to be_success
          expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 4, 1))
        end
      end

      context "when the grant date cannot be computed" do
        let(:failure) { BaseService::Result.new.service_failure!(code: "invalid_billing_schedule", message: "invalid") }

        before do
          allow(CatalogWalletCreditAllocations::RecomputeNextGrantAtService).to receive(:call!).and_raise(failure.error)
        end

        it "fails and keeps the credit allocation" do
          expect(result).not_to be_success
          expect(result.error.code).to eq("invalid_billing_schedule")
          expect(credit_allocation.reload.billing_cycles).to eq(2)
        end
      end
    end
  end

  context "with the priority" do
    let(:params) { {priority: 20} }

    it "edits it" do
      expect(result).to be_success
      expect(credit_allocation.reload.priority).to eq(20)
    end
  end

  context "with a priority above the lowest" do
    let(:params) { {priority: 51} }

    it "fails on priority and keeps the credit allocation" do
      expect(result).not_to be_success
      expect(result.error.messages).to eq({priority: ["value_is_invalid"]})
      expect(credit_allocation.reload.priority).to eq(10)
    end
  end

  context "with an explicit null credit amount" do
    let(:params) { {credit_amount: nil} }

    it "fails on credit_amount" do
      expect(result).not_to be_success
      expect(result.error.messages).to eq({credit_amount: ["value_is_mandatory"]})
    end
  end

  context "with a field of the other trigger" do
    let(:params) { {threshold_credits: "10"} }

    it "fails on that field" do
      expect(result).not_to be_success
      expect(result.error.messages).to eq({threshold_credits: ["not_supported"]})
    end
  end

  context "when the model refuses a column the request names otherwise" do
    let(:validation) do
      CatalogWalletCreditAllocations::ValidateParamsService::Result.new.tap do |validation|
        validation.attributes = {credit_amount_cents: 0}
      end
    end

    before { allow(CatalogWalletCreditAllocations::ValidateParamsService).to receive(:call).and_return(validation) }

    it "fails on the request field name and keeps the credit allocation" do
      expect(result).not_to be_success
      expect(result.error.messages.keys).to eq([:credit_amount])
      expect(credit_allocation.reload.credit_amount_cents).to eq(10_000)
    end
  end

  context "with an ongoing_balance credit allocation" do
    let(:credit_allocation) do
      create(:catalog_wallet_credit_allocation, :ongoing_balance, organization:, catalog_wallet:, code: "top_up",
        threshold_amount_cents: 2_000, purchase_amount_cents: 8_000, invoice_requires_successful_payment: true)
    end
    let(:params) { {threshold_credits: "0", purchase_amount_cents: 500, invoice_requires_successful_payment: false} }

    it "edits its fields" do
      expect(result).to be_success
      expect(credit_allocation.reload).to have_attributes(
        threshold_amount_cents: 0,
        purchase_amount_cents: 500,
        invoice_requires_successful_payment: false,
        credit_amount_cents: 10_000
      )
    end

    it "enqueues no job" do
      expect { result }.not_to have_enqueued_job
    end
  end

  context "with a differing code" do
    let(:params) { {code: "other_credits", credit_amount: "250"} }

    it "fails on code and keeps the credit allocation" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ValidationFailure)
      expect(result.error.messages).to eq({code: ["value_cannot_be_changed"]})
      expect(credit_allocation.reload).to have_attributes(code: "monthly_credits", credit_amount_cents: 10_000)
    end
  end

  context "with a differing trigger" do
    let(:params) { {trigger: "ongoing_balance"} }

    it "fails on trigger" do
      expect(result).not_to be_success
      expect(result.error.messages).to eq({trigger: ["value_cannot_be_changed"]})
    end
  end

  context "with a differing product code" do
    let(:params) { {product_code: "other_product"} }

    it "fails on product_code" do
      expect(result).not_to be_success
      expect(result.error.messages).to eq({product_code: ["value_cannot_be_changed"]})
    end
  end

  context "with a null product code" do
    let(:params) { {product_code: nil} }

    it "fails on product_code" do
      expect(result).not_to be_success
      expect(result.error.messages).to eq({product_code: ["value_cannot_be_changed"]})
    end
  end

  context "with a product filter code on a product credit allocation" do
    let(:params) { {product_filter_code: "eu"} }

    it "fails on product_filter_code" do
      expect(result).not_to be_success
      expect(result.error.messages).to eq({product_filter_code: ["value_cannot_be_changed"]})
    end
  end

  context "with the stored values sent back" do
    let(:params) do
      {code: "monthly_credits", trigger: "billing_cycle", product_code: "api_calls", product_filter_code: nil, credit_amount: "300"}
    end

    it "edits the credit allocation" do
      expect(result).to be_success
      expect(credit_allocation.reload.credit_amount_cents).to eq(30_000)
    end
  end

  context "with a product filter credit allocation" do
    let(:product_filter) { create(:product_filter, organization:, product:, code: "eu") }
    let(:credit_allocation) do
      create(:catalog_wallet_credit_allocation, organization:, catalog_wallet:, product: nil, product_filter:, code: "eu_credits")
    end

    context "with the stored values sent back" do
      let(:params) { {code: "eu_credits", product_code: "api_calls", product_filter_code: "eu", credit_amount: "300"} }

      it "edits the credit allocation" do
        expect(result).to be_success
        expect(credit_allocation.reload.credit_amount_cents).to eq(30_000)
      end
    end

    context "with a differing product filter code" do
      let(:params) { {product_filter_code: "us"} }

      it "fails on product_filter_code" do
        expect(result).not_to be_success
        expect(result.error.messages).to eq({product_filter_code: ["value_cannot_be_changed"]})
      end
    end
  end

  %i[terminated canceled].each do |status|
    context "when the contract is #{status}" do
      let(:contract) { create(:contract, status, organization:, customer:) }

      it "refuses the write and keeps the credit allocation" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("contract_not_live")
        expect(credit_allocation.reload.credit_amount_cents).to eq(10_000)
      end
    end
  end

  context "when the wallet has ended" do
    let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, contract:, currency: "USD", terminated_at: Time.current) }

    it "refuses the write and keeps the credit allocation" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ForbiddenFailure)
      expect(result.error.code).to eq("wallet_terminated")
      expect(credit_allocation.reload.credit_amount_cents).to eq(10_000)
    end
  end

  context "when the wallet was deleted before the lock" do
    before { CatalogWallet.find(catalog_wallet.id).discard! }

    it "fails and keeps the credit allocation" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(result.error.error_code).to eq("contract_wallet_not_found")
      expect(credit_allocation.reload.credit_amount_cents).to eq(10_000)
    end
  end

  context "when the credit allocation was deleted before the lock" do
    before { CatalogWalletCreditAllocation.find(credit_allocation.id).discard! }

    it "fails and keeps the credit allocation" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(result.error.error_code).to eq("credit_allocation_not_found")
      expect(CatalogWalletCreditAllocation.with_discarded.find(credit_allocation.id).credit_amount_cents).to eq(10_000)
    end
  end

  context "without a credit allocation" do
    let(:credit_allocation) { nil }

    before { allow(CatalogWalletCreditAllocations::ValidateParamsService).to receive(:call) }

    it "fails without validating the request" do
      expect(result).not_to be_success
      expect(result.error.error_code).to eq("credit_allocation_not_found")
      expect(CatalogWalletCreditAllocations::ValidateParamsService).not_to have_received(:call)
    end
  end

  context "with a plan credit allocation" do
    let(:catalog_plan) { create(:catalog_plan, organization:, currency: "USD") }
    let(:plan_wallet) { create(:plan_wallet, organization:, catalog_plan:) }
    let(:credit_allocation) do
      create(:plan_wallet_credit_allocation, organization:, plan_wallet:, product:, code: "monthly_credits",
        credit_amount_cents: 10_000, priority: 10, billing_cycles: 3)
    end
    let(:params) { {credit_amount: "250.5", priority: 20, billing_cycles: 6} }

    it "edits the credit allocation in place" do
      allocation_id = credit_allocation.id

      expect(result).to be_success
      expect(result.credit_allocation.id).to eq(allocation_id)
      expect(PlanWalletCreditAllocation.find(allocation_id)).to have_attributes(
        code: "monthly_credits",
        product:,
        credit_amount_cents: 25_050,
        priority: 20,
        billing_cycles: 6
      )
    end

    it "enqueues no job" do
      expect { result }.not_to have_enqueued_job
    end

    context "when catalog wallets are enabled" do
      let(:organization) { create(:organization, feature_flags: %w[catalog_wallets]) }
      let(:customer) { create(:customer, organization:, currency: "USD") }
      let(:product) { create(:product, organization:, code: "api_calls") }

      it "edits the billing cycles, which have no grant date to move" do
        expect(result).to be_success
        expect(credit_allocation.reload.billing_cycles).to eq(6)
      end
    end

    it "logs the update" do
      result

      expect(Utils::ActivityLog).to have_received(:produce)
        .with(credit_allocation, "plan_wallet_credit_allocation.updated", after_commit: true)
    end

    it "locks the plan wallet and the credit allocation" do
      statements = capture_sql { result }

      expect(statements).to include(
        a_string_matching(/FROM "plan_wallets".*FOR UPDATE/),
        a_string_matching(/FROM "plan_wallet_credit_allocations".*FOR UPDATE/)
      )
    end

    context "with an ongoing_balance credit allocation" do
      let(:credit_allocation) do
        create(:plan_wallet_credit_allocation, :ongoing_balance, organization:, plan_wallet:, code: "top_up",
          threshold_amount_cents: 2_000, purchase_amount_cents: 8_000, invoice_requires_successful_payment: true)
      end
      let(:params) { {threshold_credits: "0", purchase_amount_cents: 500, invoice_requires_successful_payment: false} }

      it "edits its fields" do
        expect(result).to be_success
        expect(credit_allocation.reload).to have_attributes(
          threshold_amount_cents: 0,
          purchase_amount_cents: 500,
          invoice_requires_successful_payment: false,
          credit_amount_cents: 10_000
        )
      end
    end

    context "with a differing trigger" do
      let(:params) { {trigger: "ongoing_balance"} }

      it "fails on trigger" do
        expect(result).not_to be_success
        expect(result.error.messages).to eq({trigger: ["value_cannot_be_changed"]})
      end
    end

    context "with a differing product code" do
      let(:params) { {product_code: "other_product"} }

      it "fails on product_code" do
        expect(result).not_to be_success
        expect(result.error.messages).to eq({product_code: ["value_cannot_be_changed"]})
      end
    end

    context "with a differing product filter code" do
      let(:params) { {product_filter_code: "eu"} }

      it "fails on product_filter_code" do
        expect(result).not_to be_success
        expect(result.error.messages).to eq({product_filter_code: ["value_cannot_be_changed"]})
      end
    end

    context "with the stored values sent back" do
      let(:params) do
        {code: "monthly_credits", trigger: "billing_cycle", product_code: "api_calls", product_filter_code: nil, credit_amount: "300"}
      end

      it "edits the credit allocation" do
        expect(result).to be_success
        expect(credit_allocation.reload.credit_amount_cents).to eq(30_000)
      end
    end

    context "with a new code" do
      let(:params) { {code: "renamed_credits"} }

      it "renames the credit allocation" do
        expect(result).to be_success
        expect(credit_allocation.reload.code).to eq("renamed_credits")
      end

      context "with a contract on the plan" do
        let(:contract) { create(:contract, organization:, customer:, catalog_plan:) }

        before { contract }

        it "fails on code and keeps the credit allocation" do
          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages).to eq({code: ["plan_locked"]})
          expect(credit_allocation.reload.code).to eq("monthly_credits")
        end

        it "checks the contracts under the plan wallet lock" do
          statements = capture_sql { result }

          wallet_lock = statements.index { it.match?(/FROM "plan_wallets".*FOR UPDATE/) }
          contracts_check = statements.index { it.match?(/FROM "contracts"/) }
          expect(wallet_lock).to be < contracts_check
        end
      end

      context "with a canceled contract on the plan" do
        let(:contract) { create(:contract, :canceled, organization:, customer:, catalog_plan:) }

        before { contract }

        it "renames the credit allocation" do
          expect(result).to be_success
          expect(credit_allocation.reload.code).to eq("renamed_credits")
        end
      end

      context "with the code of another kept credit allocation" do
        before { create(:plan_wallet_credit_allocation, organization:, plan_wallet:, product:, code: "renamed_credits") }

        it "fails on code and keeps the credit allocation" do
          expect(result).not_to be_success
          expect(result.error.messages).to eq({code: ["value_already_exist"]})
          expect(credit_allocation.reload.code).to eq("monthly_credits")
        end

        context "when a concurrent request wrote it after the uniqueness check" do
          let(:uniqueness_check) { PlanWalletCreditAllocation.validators_on(:code).grep(ActiveRecord::Validations::UniquenessValidator).sole }

          before { allow(uniqueness_check).to receive(:validate_each) }

          it "fails on code through the unique index" do
            expect(result).not_to be_success
            expect(result.error.messages).to eq({code: ["value_already_exist"]})
            expect(credit_allocation.reload.code).to eq("monthly_credits")
          end
        end
      end

      context "with the code of a deleted credit allocation" do
        before { create(:plan_wallet_credit_allocation, organization:, plan_wallet:, product:, code: "renamed_credits", deleted_at: Time.current) }

        it "renames the credit allocation" do
          expect(result).to be_success
          expect(credit_allocation.reload.code).to eq("renamed_credits")
        end
      end
    end

    context "with a contract on the plan" do
      let(:contract) { create(:contract, organization:, customer:, catalog_plan:) }

      before { contract }

      it "edits the credit allocation in place" do
        expect(result).to be_success
        expect(credit_allocation.reload).to have_attributes(credit_amount_cents: 25_050, priority: 20, billing_cycles: 6)
      end

      context "with the same code" do
        let(:params) { {code: "monthly_credits", credit_amount: "300"} }

        it "edits the credit allocation" do
          expect(result).to be_success
          expect(credit_allocation.reload).to have_attributes(code: "monthly_credits", credit_amount_cents: 30_000)
        end
      end
    end

    context "with a null code" do
      let(:params) { {code: nil} }

      it "fails on code" do
        expect(result).not_to be_success
        expect(result.error.messages).to eq({code: ["value_is_mandatory"]})
      end
    end

    context "when the plan wallet was deleted before the lock" do
      let(:plan_wallet) { create(:plan_wallet, organization:, catalog_plan:, deleted_at: Time.current) }

      it "fails and keeps the credit allocation" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.error_code).to eq("plan_wallet_not_found")
        expect(credit_allocation.reload.credit_amount_cents).to eq(10_000)
      end
    end

    context "when the credit allocation was deleted before the lock" do
      let(:credit_allocation) do
        create(:plan_wallet_credit_allocation, organization:, plan_wallet:, product:, code: "monthly_credits", deleted_at: Time.current)
      end

      it "fails" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.error_code).to eq("credit_allocation_not_found")
      end
    end

    context "with contracts created around the edit" do
      let(:earlier_contract) { create(:contract, :pending, organization:, customer:, catalog_plan:) }
      let(:later_contract) { create(:contract, :pending, organization:, customer:, catalog_plan:) }

      before { credit_allocation }

      it "reaches the contracts created afterwards only" do
        Contracts::MaterializeWalletsService.call!(contract: earlier_contract)
        expect(result).to be_success
        Contracts::MaterializeWalletsService.call!(contract: later_contract)

        expect(earlier_contract.wallets.sole.credit_allocations.sole)
          .to have_attributes(code: "monthly_credits", credit_amount_cents: 10_000, priority: 10, billing_cycles: 3)
        expect(later_contract.wallets.sole.credit_allocations.sole)
          .to have_attributes(code: "monthly_credits", credit_amount_cents: 25_050, priority: 20, billing_cycles: 6)
      end
    end

    context "when the activity log is sent", :capture_kafka_messages, transaction: false do
      let(:organization) { create(:organization) }
      let(:product) { create(:product, organization:, code: "api_calls") }
      let(:params) { {credit_amount: "250.5", priority: 10} }

      before { allow(Utils::ActivityLog).to receive(:available?).and_return(true) }

      it "carries the changed fields only" do
        expect(result).to be_success

        expect(kafka_messages.size).to eq(1)
        payload = JSON.parse(kafka_messages.first.fetch(:payload))
        expect(payload).to include(
          "activity_type" => "plan_wallet_credit_allocation.updated",
          "resource_id" => credit_allocation.id,
          "resource_type" => "PlanWalletCreditAllocation",
          "external_customer_id" => nil
        )
        expect(payload.fetch("activity_object")).to include("plan_code" => catalog_plan.code)
        expect(payload.fetch("activity_object_changes")).to eq({"credit_amount" => ["100.00", "250.50"]})
      end

      context "when the code is locked by a contract" do
        let(:customer) { create(:customer, organization:, currency: "USD") }
        let(:params) { {code: "renamed_credits"} }

        before { create(:contract, organization:, customer:, catalog_plan:) }

        it "sends nothing" do
          expect(result).not_to be_success
          expect(kafka_messages).to be_empty
        end
      end
    end
  end

  context "when the activity log is sent", :capture_kafka_messages, transaction: false do
    let(:organization) { create(:organization) }
    let(:customer) { create(:customer, organization:, currency: "USD") }
    let(:product) { create(:product, organization:, code: "api_calls") }
    let(:params) { {credit_amount: "250.5", priority: 10} }

    before { allow(Utils::ActivityLog).to receive(:available?).and_return(true) }

    it "carries the changed fields only" do
      expect(result).to be_success

      expect(kafka_messages.size).to eq(1)
      payload = JSON.parse(kafka_messages.first.fetch(:payload))
      expect(payload).to include(
        "activity_type" => "contract_wallet_credit_allocation.updated",
        "resource_id" => credit_allocation.id,
        "resource_type" => "CatalogWalletCreditAllocation",
        "external_customer_id" => customer.external_id
      )
      expect(payload.fetch("activity_object_changes")).to eq({"credit_amount" => ["100.00", "250.50"]})
    end

    context "when another request changed the credit allocation after it was loaded" do
      let(:params) { {credit_amount: "250.5"} }

      before do
        credit_allocation
        CatalogWalletCreditAllocation.find(credit_allocation.id).update!(priority: 20)
      end

      it "leaves out the change of the other request" do
        expect(result).to be_success
        expect(credit_allocation.reload.priority).to eq(20)

        changes = JSON.parse(kafka_messages.sole.fetch(:payload)).fetch("activity_object_changes")
        expect(changes).to eq({"credit_amount" => ["100.00", "250.50"]})
      end
    end

    context "when the update is refused" do
      let(:contract) { create(:contract, :terminated, organization:, customer:) }

      it "sends nothing" do
        expect(result).not_to be_success
        expect(kafka_messages).to be_empty
      end
    end
  end
end
