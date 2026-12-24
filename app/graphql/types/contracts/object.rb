# frozen_string_literal: true

module Types
  module Contracts
    class Object < Types::BaseObject
      graphql_name "Contract"
      description "The agreement a customer signed: an optional plan, a validity window and the billing anchor"

      dataload_association :customer, :billing_entity, :payment_method, :selected_invoice_custom_sections

      field :code, String, null: true
      field :external_id, String, null: false
      field :id, ID, null: false
      field :name, String, null: true

      field :status, Types::Contracts::StatusEnum, null: false

      field :billing_anchor_date, GraphQL::Types::ISO8601Date, null: true
      field :effective_billing_anchor_date, GraphQL::Types::ISO8601Date, null: true,
        description: "The anchor billing uses: billing_anchor_date when set, else the start day in the customer's timezone"

      field :canceled_at, GraphQL::Types::ISO8601DateTime, null: true
      field :ended_at, GraphQL::Types::ISO8601DateTime, null: true
      field :started_at, GraphQL::Types::ISO8601DateTime, null: true
      field :terminated_at, GraphQL::Types::ISO8601DateTime, null: true

      # Settings. billing_entity and payment_method are the explicitly-set
      # overrides (nil = inherit from the customer); the others carry the
      # stored value.
      field :billing_entity, Types::BillingEntities::Object, null: true
      # Also exposed as the bare id, matching the subscription read side.
      field :billing_entity_id, ID, null: true
      field :connections, [Types::Connections::Object], null: false, method: :connection_routing
      field :consolidate_invoice, Boolean, null: false
      field :currency, Types::CurrencyEnum, null: false,
        description: "The currency fees bill in, set at creation: the plan's when there is one, otherwise the requested one or the customer's"
      field :payment_method, Types::PaymentMethods::Object, null: true
      field :payment_method_type, Types::PaymentMethods::MethodTypeEnum, null: false
      field :purchase_order_number, String, null: true
      field :selected_invoice_custom_sections, [Types::InvoiceCustomSections::Object], null: true
      field :skip_invoice_custom_sections, Boolean, null: false
      field :taxes, [Types::Taxes::Object], null: false,
        description: "The contract's own taxes, which its fees take before its plan's"

      field :customer, Types::Customers::Object, null: false
      # Nullable by design: a plan-less contract prices through directly
      # attached rate cards. Exposed as `plan`, but the record lives in
      # catalog_plans, so it carries the CatalogPlan type.
      field :plan, Types::CatalogPlans::Object, null: true
      field :sync_from_plan, Boolean, null: false, method: :sync_from_plan?,
        description: "Whether the contract follows its plan"

      field :applied_rate_cards, [Types::ContractAppliedRateCards::Object], null: false
      field :applied_rate_cards_count, Integer, null: false

      field :created_at, GraphQL::Types::ISO8601DateTime, null: false
      field :updated_at, GraphQL::Types::ISO8601DateTime, null: false

      # Ended attachments are history, not cards the contract currently
      # carries. Batched across the collection so a list of contracts does not
      # fire one query per contract; both fields read the same loaded set.
      def plan
        dataloader.with(Sources::ActiveRecordAssociation, :catalog_plan).load(object)
      end

      # The customer and its billing entity hold the timezone; loading them across
      # the page keeps a list of contracts from querying them one by one.
      def effective_billing_anchor_date
        return object.billing_anchor_date if object.billing_anchor_date

        customer = dataloader.with(Sources::ActiveRecordAssociation, :customer).load(object)
        dataloader.with(Sources::ActiveRecordAssociation, :billing_entity).load(customer)
        object.effective_billing_anchor_date
      end

      def applied_rate_cards
        dataloader.with(Sources::ContractAppliedRateCards).load(object.id)
      end

      # Mirrors Contract#currency, its fallback batched so a list of contracts without a stored currency
      # doesn't query the plan, customer and organization one by one.
      def currency
        return object[:currency] if object[:currency]

        catalog_plan = dataloader.with(Sources::ActiveRecordAssociation, :catalog_plan).load(object)
        return catalog_plan.currency if catalog_plan

        customer = dataloader.with(Sources::ActiveRecordAssociation, :customer).load(object)
        return customer.currency if customer.currency

        organization = dataloader.with(Sources::ActiveRecordAssociation, :organization).load(object)
        organization.default_currency
      end

      # Latest linked first, as the REST API lists them. Both reads are batched across a list of contracts.
      def taxes
        links = dataloader.with(Sources::ActiveRecordAssociation, :applied_taxes).load(object)
        links = links.sort_by { [it.created_at, it.id] }.reverse
        dataloader.with(Sources::ActiveRecordAssociation, :tax).load_all(links).compact
      end

      def applied_rate_cards_count
        dataloader.with(Sources::ContractAppliedRateCards).load(object.id).size
      end
    end
  end
end
