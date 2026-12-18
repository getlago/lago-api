# frozen_string_literal: true

module Types
  module ActivityLogs
    class ResourceObject < Types::BaseUnion
      graphql_name "ActivityLogResourceObject"

      description "Activity log resource"

      possible_types Types::BillableMetrics::Object,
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
        Types::PaymentReceipts::Object,
        Types::Entitlement::FeatureObject,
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

      def self.resolve_type(object, _context)
        case object.class.to_s
        when "BillableMetric"
          Types::BillableMetrics::Object
        when "Plan"
          Types::Plans::Object
        when "CatalogPlan"
          Types::CatalogPlans::Object
        when "Customer"
          Types::Customers::Object
        when "Invoice"
          Types::Invoices::Object
        when "CreditNote"
          Types::CreditNotes::Object
        when "BillingEntity"
          Types::BillingEntities::Object
        when "Subscription"
          Types::Subscriptions::Object
        when "Wallet"
          Types::Wallets::Object
        when "Coupon"
          Types::Coupons::Object
        when "PaymentRequest"
          Types::PaymentRequests::Object
        when "PaymentReceipt"
          Types::PaymentReceipts::Object
        when "Entitlement::Feature"
          Types::Entitlement::FeatureObject
        when "ProductCategory"
          Types::ProductCategories::Object
        when "Product"
          Types::Products::Object
        when "ProductFilter"
          Types::ProductFilters::Object
        when "RateCard"
          Types::RateCards::Object
        when "RateCardRate"
          Types::RateCardRates::Object
        when "PlanRateCard"
          Types::PlanAppliedRateCards::Object
        when "ContractRateCard"
          Types::ContractAppliedRateCards::Object
        when "Contract"
          Types::Contracts::Object
        when "Quote"
          Types::Quotes::Object
        when "OrderForm"
          Types::OrderForms::Object
        when "Order"
          Types::Orders::Object
        when "PlanWallet"
          Types::PlanWallets::Object
        when "CatalogWallet"
          Types::ContractWallets::Object
        when "PlanWalletCreditAllocation", "CatalogWalletCreditAllocation"
          Types::CatalogWallets::CreditAllocations::Object
        else
          raise "Unexpected activity log resource type: #{object.inspect}"
        end
      end
    end
  end
end
