# frozen_string_literal: true

require "rails_helper"

describe "Plan billing scope is inherited and can be overridden before activation" do
  let_it_be(:organization) { create(:organization, feature_flags: ["product_catalog"], webhook_url: nil) }
  let_it_be(:customer) { create(:customer, organization:, timezone: "UTC", currency: "EUR") }
  let_it_be(:product) { create(:product, :fixed, :standalone, organization:) }
  let_it_be(:rate_card) { create(:rate_card, organization:, product:, currency: "EUR", billing_timing: "arrears", proration: true) }
  let_it_be(:catalog_plan) { create(:catalog_plan, organization:, currency: "EUR") }

  let(:contract) { organization.contracts.find_by!(external_id: "scope-contract") }
  let(:card) { contract.applied_rate_cards.sole }
  let(:plan_scope) { "segment" }
  let(:contract_scope) { nil }
  let(:resolved_scope) { "segment" }
  let(:contract_status) { nil }
  let(:first_billing_at) { (resolved_scope == "segment") ? Time.utc(2027, 2, 15) : Time.utc(2027, 3, 1) }

  around do |example|
    travel_to(Time.utc(2027, 1, 30))
    example.run
  ensure
    travel_back
  end

  before do
    stub_pdf_generation
    create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2027, 2, 1),
      rate_properties: {"amount" => "1"}, billing_interval_count: 1, billing_interval_unit: "month")
    create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2027, 2, 15),
      rate_properties: {"amount" => "2"}, billing_interval_count: 1, billing_interval_unit: "month")

    api_call do
      post_with_token(organization, "/api/v2/plans/#{catalog_plan.code}/applied_rate_cards",
        {applied_rate_card: {rate_card_code: rate_card.code, units: 28, billing_scope: plan_scope}.compact})
    end
    api_call do
      post_with_token(organization, "/api/v2/contracts", {contract: {
        external_id: "scope-contract", code: "initial", external_customer_id: customer.external_id,
        plan_code: catalog_plan.code, started_at: "2027-02-01T00:00:00Z", status: contract_status
      }.compact})
    end
    if contract_scope
      api_call do
        put_with_token(organization, "/api/v2/contracts/#{contract.external_id}/applied_rate_cards/#{rate_card.code}",
          {applied_rate_card: {billing_scope: contract_scope}})
      end
    end
  end

  shared_examples "bills the resolved scope" do
    it "uses it for the stored card, clock, current usage and invoices without changing segment prices" do
      expect(card.reload).to have_attributes(billing_scope: resolved_scope, next_billing_at: first_billing_at)
      api_call { get_with_token(organization, "/api/v2/contracts/#{contract.external_id}/applied_rate_cards/#{rate_card.code}") }
      expect(json[:applied_rate_card][:billing_scope]).to eq(resolved_scope)

      if contract_status == "draft"
        api_call { post_with_token(organization, "/api/v2/contracts/#{contract.external_id}/publish") }
      end
      travel_to(Time.utc(2027, 2, 20)) do
        perform_enqueued_jobs { Clock::ActivateContractsJob.perform_now }
        api_call { get_with_token(organization, "/api/v2/contracts/#{contract.external_id}/current_usage", {apply_taxes: false}) }
        # 28 seats × (1 EUR × 14/28 days + 2 EUR × 14/28 days) = 42 EUR.
        expect(json[:current_usage][:amount_cents]).to eq((resolved_scope == "segment") ? 2800 : 4200)
        expect(json[:current_usage][:rate_cards].sole[:segments].map { it[:amount_cents] })
          .to eq((resolved_scope == "segment") ? [2800] : [1400, 2800])
      end

      travel_to(Time.utc(2027, 3, 1, 0, 17)) do
        perform_enqueued_jobs do
          Clock::ScheduleBillingOperationsJob.perform_now
          Clock::ProcessBillingOperationsJob.perform_now
        end
        invoices = Invoice.where(customer:)
        expect(invoices.pluck(:status)).to eq(["finalized"] * ((resolved_scope == "segment") ? 2 : 1))
        expect(invoices.sum(:total_amount_cents)).to eq(4200)
        expect(Fee.where(contract:).order(:amount_cents).pluck(:amount_cents)).to eq([1400, 2800])
        expect do
          perform_enqueued_jobs do
            Clock::ScheduleBillingOperationsJob.perform_now
            Clock::ProcessBillingOperationsJob.perform_now
          end
        end.to not_change(Invoice, :count).and not_change(Fee, :count)
      end
    end
  end

  include_examples "bills the resolved scope"

  context "with an explicit cycle override on a draft" do
    let(:contract_scope) { "cycle" }
    let(:resolved_scope) { "cycle" }
    let(:contract_status) { "draft" }

    include_examples "bills the resolved scope"
  end

  context "with an explicit segment override on a cycle plan" do
    let(:plan_scope) { "cycle" }
    let(:contract_scope) { "segment" }

    include_examples "bills the resolved scope"
  end

  context "when both scopes are omitted" do
    let(:plan_scope) { nil }
    let(:resolved_scope) { "cycle" }

    include_examples "bills the resolved scope"
  end
end
