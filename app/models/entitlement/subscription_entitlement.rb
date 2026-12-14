# frozen_string_literal: true

module Entitlement
  class SubscriptionEntitlement
    include ActiveModel::Model
    include ActiveModel::Attributes

    attribute :organization_id, :string
    attribute :entitlement_feature_id, :string
    attribute :code, :string
    attribute :name, :string
    attribute :description, :string
    attribute :plan_entitlement_id, :string
    attribute :sub_entitlement_id, :string
    attribute :plan_id, :string
    attribute :subscription_id, :string
    attribute :ordering_date, :datetime

    attribute :privileges

    # The contract of a contract read: its own rows only carry its id, and the plan rows none.
    attr_accessor :contract

    # Catalog plan values removed for a contract, never part of `privileges`, filled only by the contract read.
    attr_writer :removed_privileges

    # `privileges` and `removed_privileges` merged in the privilege order of the read, set by the query.
    attr_writer :values_with_removed

    def self.for_subscription(subscription)
      SubscriptionEntitlementQuery.call(
        organization: subscription.organization,
        filters: {
          subscription_id: subscription.id,
          plan_id: subscription.plan.parent_id || subscription.plan.id
        }
      )
    end

    # Catalog plans have no parent, so there is no fallback as for subscriptions.
    def self.for_contract(contract)
      SubscriptionEntitlementQuery.call(
        organization: contract.organization,
        filters: {
          contract_id: contract.id,
          catalog_plan_id: contract.catalog_plan_id
        }
      ).each { it.contract = contract }
    end

    # The entitlement of one feature on a contract, nil when the feature does not apply to it.
    def self.for_contract_feature(contract, feature)
      for_contract(contract).find { it.entitlement_feature_id == feature.id }
    end

    def removed_privileges = @removed_privileges || []

    def values_with_removed = @values_with_removed || privileges || []

    def to_h
      h = attributes
      h["privileges"] = (h["privileges"] || []).map(&:to_h).index_by { |p| p[:code] }
      h.with_indifferent_access
    end
  end
end
