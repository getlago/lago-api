# frozen_string_literal: true

require "rails_helper"

RSpec.describe Types::ActivityLogs::ResourceObject do
  subject { described_class }

  it "has the correct graphql name" do
    expect(subject.graphql_name).to eq("ActivityLogResourceObject")
  end

  it "includes the correct possible types" do
    expect(subject.possible_types).to contain_exactly(
      Types::BillableMetrics::Object,
      Types::Plans::Object,
      Types::CatalogPlans::Object,
      Types::Customers::Object,
      Types::Invoices::Object,
      Types::CreditNotes::Object,
      Types::BillingEntities::Object,
      Types::Subscriptions::Object,
      Types::Wallets::Object,
      Types::Coupons::Object,
      Types::PaymentRequests::Object,
      Types::Entitlement::FeatureObject,
      Types::PaymentReceipts::Object,
      Types::ProductCategories::Object,
      Types::Products::Object,
      Types::ProductFilters::Object,
      Types::RateCards::Object,
      Types::RateCardRates::Object,
      Types::PlanAppliedRateCards::Object,
      Types::ContractAppliedRateCards::Object,
      Types::Contracts::Object,
      Types::Quotes::Object,
      Types::OrderForms::Object,
      Types::Orders::Object,
      Types::PlanWallets::Object,
      Types::ContractWallets::Object,
      Types::CatalogWallets::CreditAllocations::Object
    )
  end

  it "resolves every resource type an activity log can name" do
    Clickhouse::ActivityLog::RESOURCE_TYPES.values.each do |resource_type|
      expect(subject.possible_types).to include(subject.resolve_type(resource_type.constantize.new, nil)), resource_type
    end
  end

  describe ".resolve_type" do
    let(:billable_metric) { create(:billable_metric) }
    let(:plan) { create(:plan) }
    let(:catalog_plan) { create(:catalog_plan) }
    let(:customer) { create(:customer) }
    let(:invoice) { create(:invoice) }
    let(:credit_note) { create(:credit_note) }
    let(:billing_entity) { create(:billing_entity) }
    let(:subscription) { create(:subscription) }
    let(:wallet) { create(:wallet) }
    let(:coupon) { create(:coupon) }
    let(:payment_request) { create(:payment_request) }
    let(:feature) { create(:feature) }
    let(:product_category) { create(:product_category) }
    let(:product) { create(:product) }
    let(:product_filter) { create(:product_filter) }
    let(:rate_card) { create(:rate_card) }
    let(:rate_card_rate) { create(:rate_card_rate) }
    let(:plan_rate_card) { create(:plan_rate_card) }
    let(:contract_rate_card) { create(:contract_rate_card) }
    let(:contract) { create(:contract) }
    let(:quote) { create(:quote) }
    let(:order_form) { create(:order_form) }
    let(:order) { create(:order) }
    let(:plan_wallet) { create(:plan_wallet) }
    let(:catalog_wallet) { create(:catalog_wallet) }
    let(:plan_wallet_credit_allocation) { create(:plan_wallet_credit_allocation) }
    let(:catalog_wallet_credit_allocation) { create(:catalog_wallet_credit_allocation) }

    it "returns Types::BillableMetrics::Object for BillableMetric objects" do
      expect(subject.resolve_type(billable_metric, {})).to eq(Types::BillableMetrics::Object)
    end

    it "returns Types::Plans::Object for Plan objects" do
      expect(subject.resolve_type(plan, {})).to eq(Types::Plans::Object)
    end

    it "returns Types::CatalogPlans::Object for CatalogPlan objects" do
      expect(subject.resolve_type(catalog_plan, {})).to eq(Types::CatalogPlans::Object)
    end

    it "returns Types::Customers::Object for Customer objects" do
      expect(subject.resolve_type(customer, {})).to eq(Types::Customers::Object)
    end

    it "returns Types::Invoices::Object for Invoice objects" do
      expect(subject.resolve_type(invoice, {})).to eq(Types::Invoices::Object)
    end

    it "returns Types::CreditNotes::Object for CreditNote objects" do
      expect(subject.resolve_type(credit_note, {})).to eq(Types::CreditNotes::Object)
    end

    it "returns Types::BillingEntities::Object for BillingEntity objects" do
      expect(subject.resolve_type(billing_entity, {})).to eq(Types::BillingEntities::Object)
    end

    it "returns Types::Subscriptions::Object for Subscription objects" do
      expect(subject.resolve_type(subscription, {})).to eq(Types::Subscriptions::Object)
    end

    it "returns Types::Wallets::Object for Wallet objects" do
      expect(subject.resolve_type(wallet, {})).to eq(Types::Wallets::Object)
    end

    it "returns Types::Coupons::Object for Coupon objects" do
      expect(subject.resolve_type(coupon, {})).to eq(Types::Coupons::Object)
    end

    it "raises an error for unexpected types" do
      expect { subject.resolve_type("Unexpected", {}) }.to raise_error(StandardError)
    end

    it "returns Types::PaymentRequests::Object for PaymentRequest objects" do
      expect(subject.resolve_type(payment_request, {})).to eq(Types::PaymentRequests::Object)
    end

    it "returns Types::Entitlement::FeatureObject for Feature objects" do
      expect(subject.resolve_type(feature, {})).to eq(Types::Entitlement::FeatureObject)
    end

    it "returns Types::ProductCategories::Object for ProductCategory objects" do
      expect(subject.resolve_type(product_category, {})).to eq(Types::ProductCategories::Object)
    end

    it "returns Types::Products::Object for Product objects" do
      expect(subject.resolve_type(product, {})).to eq(Types::Products::Object)
    end

    it "returns Types::ProductFilters::Object for ProductFilter objects" do
      expect(subject.resolve_type(product_filter, {})).to eq(Types::ProductFilters::Object)
    end

    it "returns Types::RateCards::Object for RateCard objects" do
      expect(subject.resolve_type(rate_card, {})).to eq(Types::RateCards::Object)
    end

    it "returns the corresponding GraphQL object types for rate card rates and contracts" do
      expect(subject.resolve_type(rate_card_rate, {})).to eq(Types::RateCardRates::Object)
      expect(subject.resolve_type(plan_rate_card, {})).to eq(Types::PlanAppliedRateCards::Object)
      expect(subject.resolve_type(contract_rate_card, {})).to eq(Types::ContractAppliedRateCards::Object)
      expect(subject.resolve_type(contract, {})).to eq(Types::Contracts::Object)
    end

    it "returns Types::Quotes::Object for Quote objects" do
      expect(subject.resolve_type(quote, {})).to eq(Types::Quotes::Object)
    end

    it "returns Types::OrderForms::Object for OrderForm objects" do
      expect(subject.resolve_type(order_form, {})).to eq(Types::OrderForms::Object)
    end

    it "returns Types::Orders::Object for Order objects" do
      expect(subject.resolve_type(order, {})).to eq(Types::Orders::Object)
    end

    it "returns Types::PlanWallets::Object for PlanWallet objects" do
      expect(subject.resolve_type(plan_wallet, {})).to eq(Types::PlanWallets::Object)
    end

    it "returns Types::ContractWallets::Object for CatalogWallet objects" do
      expect(subject.resolve_type(catalog_wallet, {})).to eq(Types::ContractWallets::Object)
    end

    it "returns Types::CatalogWallets::CreditAllocations::Object for plan and contract credit allocations" do
      expect(subject.resolve_type(plan_wallet_credit_allocation, {})).to eq(Types::CatalogWallets::CreditAllocations::Object)
      expect(subject.resolve_type(catalog_wallet_credit_allocation, {})).to eq(Types::CatalogWallets::CreditAllocations::Object)
    end
  end
end
