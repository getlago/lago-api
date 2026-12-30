# frozen_string_literal: true

module Contracts
  # Shared resolution, validation and assignment of a contract's billing entity,
  # invoicing and payment settings for the create and update services. Expects
  # the host to expose `organization`, `customer`, `catalog_plan`, `params` and `result`.
  module SettingsResolvable
    extend ActiveSupport::Concern

    BOOLEANS = {true => true, "true" => true, false => false, "false" => false}.freeze

    private

    # Nil when it is omitted, null or not a boolean.
    def requested_sync_from_plan
      BOOLEANS[params[:sync_from_plan]]
    end

    # Waits for a deletion of the plan, which locks it FOR UPDATE. A change of its code or currency waits
    # for this contract. Other contracts and plan edits do not, unless the contract copies the plan's
    # entitlements and taxes, which must not change in the middle of the copy.
    def lock_plan_for_contract!(synced:)
      lock_plan!(catalog_plan, lock: synced ? "FOR KEY SHARE" : "FOR SHARE")
    end

    # The taxes that a contract which doesn't follow its plan takes a copy of, unless the request or the contract has its own.
    # None without a plan.
    def plan_tax_codes
      @plan_tax_codes ||= catalog_plan ? catalog_plan.taxes.pluck(:code) : []
    end

    # Explicit billing-entity override; nil (no id) inherits the customer's.
    def billing_entity
      return @billing_entity if defined?(@billing_entity)

      @billing_entity = params[:billing_entity_id].present? ? organization.billing_entities.find_by(id: params[:billing_entity_id]) : nil
    end

    # Nested payment-method reference input {payment_method_id, payment_method_type}.
    def payment_method_params
      params[:payment_method] || {}
    end

    # Payment methods are scoped to the contract's customer.
    def payment_method
      return @payment_method if defined?(@payment_method)

      @payment_method = payment_method_params[:payment_method_id].present? ? customer.payment_methods.find_by(id: payment_method_params[:payment_method_id]) : nil
    end

    # Validates the references and their combination; returns a failed result to
    # bail on, or nil when they are valid. Sets the resolved payment method on
    # the result for PaymentMethods::ValidateService (manual + a concrete method
    # is contradictory).
    def settings_references_failure
      return result.not_found_failure!(resource: "billing_entity") if params[:billing_entity_id].present? && billing_entity.nil?
      return result.not_found_failure!(resource: "payment_method") if payment_method_params[:payment_method_id].present? && payment_method.nil?

      result.payment_method = payment_method
      return result unless PaymentMethods::ValidateService.new(result, payment_method: params[:payment_method]).valid?

      nil
    end

    # Connection overrides are resolved against the customer's connections when attached, inside the
    # transaction: this only checks their shape and the rollout flag. Returns a failed result or nil.
    def connections_failure
      return if params[:connections].blank?
      return result.forbidden_failure! unless organization.feature_flag_enabled?(:multi_connection)

      validator = BillingObjectConnections::ValidateService.new(result, connections: params[:connections])
      return if validator.valid?

      result.validation_failure!(errors: {connections: validator.error_codes})
    end

    # Applies the provided settings to a contract. Omitted values keep the
    # record's current value (a new record already carries the NOT NULL column
    # defaults); an explicit null clears the billing-entity override and the
    # purchase order number.
    def apply_settings(contract)
      contract.billing_entity = billing_entity if params.key?(:billing_entity_id)
      contract.consolidate_invoice = params[:consolidate_invoice] unless params[:consolidate_invoice].nil?
      contract.purchase_order_number = params[:purchase_order_number] if params.key?(:purchase_order_number)
      contract.payment_method = payment_method if payment_method_params.key?(:payment_method_id)
      contract.payment_method_type = payment_method_params[:payment_method_type] if payment_method_params[:payment_method_type].present?
    end
  end
end
