# frozen_string_literal: true

module Clickhouse
  class ActivityLog < BaseRecord
    RESOURCE_TYPES_WITH_DISCARDED = %w[
      BillableMetric Plan CatalogPlan Customer BillingEntity Coupon ProductCategory Product ProductFilter RateCard
      RateCardRate PlanRateCard ContractRateCard PlanWallet CatalogWallet CatalogWalletCreditAllocation
      PlanWalletCreditAllocation
    ].freeze

    RESOURCE_TYPES = {
      billable_metric: "BillableMetric",
      plan: "Plan",
      catalog_plan: "CatalogPlan",
      customer: "Customer",
      invoice: "Invoice",
      credit_note: "CreditNote",
      billing_entity: "BillingEntity",
      subscription: "Subscription",
      wallet: "Wallet",
      coupon: "Coupon",
      payment_receipt: "PaymentReceipt",
      payment_request: "PaymentRequest",
      feature: "Entitlement::Feature",
      product_category: "ProductCategory",
      product: "Product",
      product_filter: "ProductFilter",
      rate_card: "RateCard",
      rate_card_rate: "RateCardRate",
      plan_rate_card: "PlanRateCard",
      plan_wallet: "PlanWallet",
      contract_rate_card: "ContractRateCard",
      contract_wallet: "CatalogWallet",
      contract_wallet_credit_allocation: "CatalogWalletCreditAllocation",
      plan_wallet_credit_allocation: "PlanWalletCreditAllocation",
      contract: "Contract",
      quote: "Quote",
      order_form: "OrderForm",
      order: "Order"
    }.freeze

    ACTIVITY_TYPES = {
      billable_metric_created: "billable_metric.created",
      billable_metric_updated: "billable_metric.updated",
      billable_metric_deleted: "billable_metric.deleted",
      billable_metric_copied_to_production: "billable_metric.copied_to_production",
      plan_created: "plan.created",
      plan_updated: "plan.updated",
      plan_deleted: "plan.deleted",
      plan_copied_to_production: "plan.copied_to_production",
      customer_created: "customer.created",
      customer_updated: "customer.updated",
      customer_deleted: "customer.deleted",
      invoice_drafted: "invoice.drafted",
      invoice_ready_to_finalize: "invoice.ready_to_finalize",
      invoice_failed: "invoice.failed",
      invoice_created: "invoice.created",
      invoice_one_off_created: "invoice.one_off_created",
      invoice_paid_credit_added: "invoice.paid_credit_added",
      invoice_generated: "invoice.generated",
      invoice_payment_status_updated: "invoice.payment_status_updated",
      invoice_payment_overdue: "invoice.payment_overdue",
      invoice_voided: "invoice.voided",
      invoice_deleted: "invoice.deleted",
      invoice_regenerated: "invoice.regenerated",
      invoice_payment_failure: "invoice.payment_failure",
      payment_receipt_created: "payment_receipt.created",
      payment_receipt_generated: "payment_receipt.generated",
      credit_note_created: "credit_note.created",
      credit_note_generated: "credit_note.generated",
      credit_note_refund_failure: "credit_note.refund_failure",
      billing_entities_created: "billing_entities.created",
      billing_entities_updated: "billing_entities.updated",
      billing_entities_deleted: "billing_entities.deleted",
      subscription_canceled: "subscription.canceled",
      subscription_incomplete: "subscription.incomplete",
      subscription_started: "subscription.started",
      subscription_terminated: "subscription.terminated",
      subscription_updated: "subscription.updated",
      wallet_created: "wallet.created",
      wallet_updated: "wallet.updated",
      wallet_transaction_payment_failure: "wallet_transaction.payment_failure",
      wallet_transaction_created: "wallet_transaction.created",
      wallet_transaction_updated: "wallet_transaction.updated",
      payment_recorded: "payment.recorded",
      coupon_created: "coupon.created",
      coupon_updated: "coupon.updated",
      coupon_deleted: "coupon.deleted",
      coupon_copied_to_production: "coupon.copied_to_production",
      applied_coupon_created: "applied_coupon.created",
      applied_coupon_deleted: "applied_coupon.deleted",
      payment_request_created: "payment_request.created",
      email_sent: "email.sent",
      feature_created: "feature.created",
      feature_deleted: "feature.deleted",
      feature_updated: "feature.updated",
      feature_copied_to_production: "feature.copied_to_production",
      product_category_created: "product_category.created",
      product_category_updated: "product_category.updated",
      product_category_deleted: "product_category.deleted",
      product_category_copied_to_production: "product_category.copied_to_production",
      product_created: "product.created",
      product_updated: "product.updated",
      product_deleted: "product.deleted",
      product_copied_to_production: "product.copied_to_production",
      product_filter_created: "product_filter.created",
      product_filter_updated: "product_filter.updated",
      product_filter_deleted: "product_filter.deleted",
      rate_card_created: "rate_card.created",
      rate_card_updated: "rate_card.updated",
      rate_card_deleted: "rate_card.deleted",
      rate_card_copied_to_production: "rate_card.copied_to_production",
      rate_card_rate_created: "rate_card_rate.created",
      rate_card_rate_updated: "rate_card_rate.updated",
      rate_card_rate_deleted: "rate_card_rate.deleted",
      plan_rate_card_created: "plan_rate_card.created",
      plan_rate_card_updated: "plan_rate_card.updated",
      plan_rate_card_deleted: "plan_rate_card.deleted",
      plan_rate_card_copied_to_production: "plan_rate_card.copied_to_production",
      plan_wallet_created: "plan_wallet.created",
      plan_wallet_updated: "plan_wallet.updated",
      plan_wallet_deleted: "plan_wallet.deleted",
      plan_entitlement_created: "plan_entitlement.created",
      plan_entitlement_updated: "plan_entitlement.updated",
      plan_entitlement_deleted: "plan_entitlement.deleted",
      contract_entitlement_created: "contract_entitlement.created",
      contract_entitlement_updated: "contract_entitlement.updated",
      contract_entitlement_deleted: "contract_entitlement.deleted",
      contract_rate_card_created: "contract_rate_card.created",
      contract_rate_card_updated: "contract_rate_card.updated",
      contract_rate_card_deleted: "contract_rate_card.deleted",
      contract_wallet_created: "contract_wallet.created",
      contract_wallet_updated: "contract_wallet.updated",
      contract_wallet_deleted: "contract_wallet.deleted",
      contract_wallet_credit_allocation_created: "contract_wallet_credit_allocation.created",
      contract_wallet_credit_allocation_updated: "contract_wallet_credit_allocation.updated",
      contract_wallet_credit_allocation_deleted: "contract_wallet_credit_allocation.deleted",
      plan_wallet_credit_allocation_created: "plan_wallet_credit_allocation.created",
      plan_wallet_credit_allocation_updated: "plan_wallet_credit_allocation.updated",
      plan_wallet_credit_allocation_deleted: "plan_wallet_credit_allocation.deleted",
      contract_created: "contract.created",
      contract_updated: "contract.updated",
      contract_published: "contract.published",
      contract_started: "contract.started",
      contract_terminated: "contract.terminated",
      contract_canceled: "contract.canceled",
      quote_created: "quote.created",
      quote_updated: "quote.updated",
      quote_approved: "quote.approved",
      quote_voided: "quote.voided",
      quote_version_created: "quote.version_created",
      order_form_created: "order_form.created",
      order_form_signed: "order_form.signed",
      order_form_file_uploaded: "order_form.file_uploaded",
      order_form_expired: "order_form.expired",
      order_form_voided: "order_form.voided",
      order_created: "order.created",
      order_executed: "order.executed"
    }

    self.table_name = "activity_logs"
    self.primary_key = nil

    belongs_to :organization
    belongs_to :resource, polymorphic: true

    belongs_to :customer,
      -> { with_discarded },
      primary_key: :external_id,
      foreign_key: :external_customer_id,
      optional: true

    belongs_to :subscription,
      primary_key: :external_id,
      foreign_key: :external_subscription_id,
      optional: true

    belongs_to :user, optional: true
    belongs_to :api_key, optional: true

    before_save :ensure_activity_id

    # TODO: Remove this once we have soft deletion everywhere
    def resource
      return nil if resource_type.blank? || resource_id.blank?

      klass = resource_type.safe_constantize
      if RESOURCE_TYPES_WITH_DISCARDED.include?(resource_type)
        klass.with_discarded.find_by(organization_id: organization.id, id: resource_id)
      else
        klass.find_by(organization_id: organization.id, id: resource_id)
      end
    end

    private

    def ensure_activity_id
      self.activity_id = SecureRandom.uuid if activity_id.blank?
    end
  end
end

# == Schema Information
#
# Table name: activity_logs
# Database name: clickhouse
#
#  activity_object          :string
#  activity_object_changes  :string
#  activity_source          :Enum8('api' = 1, not null
#  activity_type            :string           not null
#  logged_at                :datetime         not null
#  resource_type            :string           not null
#  created_at               :datetime         not null
#  activity_id              :string           not null
#  api_key_id               :string
#  external_customer_id     :string
#  external_subscription_id :string
#  organization_id          :string           not null
#  resource_id              :string           not null
#  user_id                  :string
#
