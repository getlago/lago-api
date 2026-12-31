# frozen_string_literal: true

require Rails.root.join("lib/lago_http_client/lago_http_client")

class SendWebhookJob < ApplicationJob
  # Raised for a webhook type this process does not know, for example on a worker that still runs the previous
  # release during a rolling deploy. Retrying gives a worker with the new release time to take the job.
  class UnknownWebhookTypeError < StandardError; end

  queue_as { self.class.queue_for(arguments.first) }

  retry_on UnknownWebhookTypeError, wait: :polynomially_longer, attempts: 5

  retry_on ActiveJob::DeserializationError, wait: :polynomially_longer, attempts: 6

  # Retry when S3 throttles queries.
  retry_on "Aws::S3::Errors::SlowDown", wait: :polynomially_longer, attempts: 6

  WEBHOOK_SERVICES = {
    "add_on.created" => Webhooks::AddOns::CreatedService,
    "add_on.updated" => Webhooks::AddOns::UpdatedService,
    "add_on.deleted" => Webhooks::AddOns::DeletedService,
    "alert.resolved" => Webhooks::UsageMonitoring::AlertResolvedService,
    "alert.triggered" => Webhooks::UsageMonitoring::AlertTriggeredService,
    "billable_metric.created" => Webhooks::BillableMetrics::CreatedService,
    "billable_metric.updated" => Webhooks::BillableMetrics::UpdatedService,
    "billable_metric.deleted" => Webhooks::BillableMetrics::DeletedService,
    "coupon.created" => Webhooks::Coupons::CreatedService,
    "coupon.updated" => Webhooks::Coupons::UpdatedService,
    "coupon.deleted" => Webhooks::Coupons::DeletedService,
    "coupon.terminated" => Webhooks::Coupons::TerminatedService,
    "dunning_campaign.finished" => Webhooks::DunningCampaigns::FinishedService,
    "invoice.created" => Webhooks::Invoices::CreatedService,
    "invoice.one_off_created" => Webhooks::Invoices::OneOffCreatedService,
    "invoice.paid_credit_added" => Webhooks::Invoices::PaidCreditAddedService,
    "invoice.generated" => Webhooks::Invoices::GeneratedService,
    "invoice.drafted" => Webhooks::Invoices::DraftedService,
    "invoice.ready_to_finalize" => Webhooks::Invoices::ReadyToFinalizeService,
    "invoice.voided" => Webhooks::Invoices::VoidedService,
    "invoice.deleted" => Webhooks::Invoices::DeletedService,
    "invoice.payment_dispute_lost" => Webhooks::Invoices::PaymentDisputeLostService,
    "invoice.payment_status_updated" => Webhooks::Invoices::PaymentStatusUpdatedService,
    "invoice.payment_overdue" => Webhooks::Invoices::PaymentOverdueService,
    "invoice.payment_failure" => Webhooks::PaymentProviders::InvoicePaymentFailureService,
    "invoice.resynced" => Webhooks::Invoices::ResyncedService,
    "event.error" => Webhooks::Events::ErrorService,
    "events.errors" => Webhooks::Events::ValidationErrorsService,
    "fee.created" => Webhooks::Fees::PayInAdvanceCreatedService,
    "fee.tax_provider_error" => Webhooks::Integrations::Taxes::FeeErrorService,
    "customer.created" => Webhooks::Customers::CreatedService,
    "customer.updated" => Webhooks::Customers::UpdatedService,
    "customer.accounting_provider_created" => Webhooks::Integrations::AccountingCustomerCreatedService,
    "customer.accounting_provider_error" => Webhooks::Integrations::AccountingCustomerErrorService,
    "customer.crm_provider_created" => Webhooks::Integrations::CrmCustomerCreatedService,
    "customer.crm_provider_error" => Webhooks::Integrations::CrmCustomerErrorService,
    "customer.payment_provider_created" => Webhooks::PaymentProviders::CustomerCreatedService,
    "customer.payment_provider_error" => Webhooks::PaymentProviders::CustomerErrorService,
    "customer.checkout_url_generated" => Webhooks::PaymentProviders::CustomerCheckoutService,
    "customer.tax_provider_error" => Webhooks::Integrations::Taxes::ErrorService,
    "customer.vies_check" => Webhooks::Customers::ViesCheckService,
    "credit_note.created" => Webhooks::CreditNotes::CreatedService,
    "credit_note.generated" => Webhooks::CreditNotes::GeneratedService,
    "credit_note.refund_failure" => Webhooks::CreditNotes::PaymentProviderRefundFailureService,
    "integration.provider_error" => Webhooks::Integrations::ProviderErrorService,
    "order.created" => Webhooks::Orders::CreatedService,
    "order.executed" => Webhooks::Orders::ExecutedService,
    "order_form.created" => Webhooks::OrderForms::CreatedService,
    "order_form.signed" => Webhooks::OrderForms::SignedService,
    "order_form.expired" => Webhooks::OrderForms::ExpiredService,
    "order_form.voided" => Webhooks::OrderForms::VoidedService,
    "payment.requires_action" => Webhooks::Payments::RequiresActionService,
    "payment.succeeded" => Webhooks::Payments::SucceededService,
    "payment_provider.error" => Webhooks::PaymentProviders::ErrorService,
    "payment_receipt.created" => Webhooks::PaymentReceipts::CreatedService,
    "payment_receipt.generated" => Webhooks::PaymentReceipts::GeneratedService,
    "payment_request.created" => Webhooks::PaymentRequests::CreatedService,
    "payment_request.payment_failure" => Webhooks::PaymentProviders::PaymentRequestPaymentFailureService,
    "payment_request.payment_status_updated" => Webhooks::PaymentRequests::PaymentStatusUpdatedService,
    "plan.created" => Webhooks::Plans::CreatedService,
    "plan.deleted" => Webhooks::Plans::DeletedService,
    "plan.updated" => Webhooks::Plans::UpdatedService,
    "product_category.created" => Webhooks::ProductCategories::CreatedService,
    "product_category.updated" => Webhooks::ProductCategories::UpdatedService,
    "product_category.deleted" => Webhooks::ProductCategories::DeletedService,
    "product.created" => Webhooks::Products::CreatedService,
    "product.updated" => Webhooks::Products::UpdatedService,
    "product.deleted" => Webhooks::Products::DeletedService,
    "product_filter.created" => Webhooks::ProductFilters::CreatedService,
    "product_filter.updated" => Webhooks::ProductFilters::UpdatedService,
    "product_filter.deleted" => Webhooks::ProductFilters::DeletedService,
    "rate_card.created" => Webhooks::RateCards::CreatedService,
    "rate_card.updated" => Webhooks::RateCards::UpdatedService,
    "rate_card.deleted" => Webhooks::RateCards::DeletedService,
    "rate_card_rate.created" => Webhooks::RateCardRates::CreatedService,
    "rate_card_rate.updated" => Webhooks::RateCardRates::UpdatedService,
    "rate_card_rate.deleted" => Webhooks::RateCardRates::DeletedService,
    "plan_rate_card.created" => Webhooks::PlanRateCards::CreatedService,
    "plan_rate_card.updated" => Webhooks::PlanRateCards::UpdatedService,
    "plan_rate_card.deleted" => Webhooks::PlanRateCards::DeletedService,
    "plan_entitlement.created" => Webhooks::PlanEntitlements::CreatedService,
    "plan_entitlement.updated" => Webhooks::PlanEntitlements::UpdatedService,
    "plan_entitlement.deleted" => Webhooks::PlanEntitlements::DeletedService,
    "contract_rate_card.created" => Webhooks::ContractRateCards::CreatedService,
    "contract_rate_card.updated" => Webhooks::ContractRateCards::UpdatedService,
    "contract_rate_card.deleted" => Webhooks::ContractRateCards::DeletedService,
    "contract_entitlement.created" => Webhooks::ContractEntitlements::CreatedService,
    "contract_entitlement.updated" => Webhooks::ContractEntitlements::UpdatedService,
    "contract_entitlement.deleted" => Webhooks::ContractEntitlements::DeletedService,
    "plan_wallet.created" => Webhooks::PlanWallets::CreatedService,
    "plan_wallet.updated" => Webhooks::PlanWallets::UpdatedService,
    "plan_wallet.deleted" => Webhooks::PlanWallets::DeletedService,
    "contract_wallet.created" => Webhooks::ContractWallets::CreatedService,
    "contract_wallet.updated" => Webhooks::ContractWallets::UpdatedService,
    "contract_wallet_transaction.created" => Webhooks::ContractWalletTransactions::CreatedService,
    "contract_wallet_transaction.updated" => Webhooks::ContractWalletTransactions::UpdatedService,
    "contract_wallet_transaction.payment_failure" => Webhooks::ContractWalletTransactions::PaymentFailureService,
    "contract.created" => Webhooks::Contracts::CreatedService,
    "contract.updated" => Webhooks::Contracts::UpdatedService,
    "contract.published" => Webhooks::Contracts::PublishedService,
    "contract.started" => Webhooks::Contracts::StartedService,
    "contract.terminated" => Webhooks::Contracts::TerminatedService,
    "contract.canceled" => Webhooks::Contracts::CanceledService,
    "feature.created" => Webhooks::Features::CreatedService,
    "feature.updated" => Webhooks::Features::UpdatedService,
    "feature.deleted" => Webhooks::Features::DeletedService,
    "quote.created" => Webhooks::Quotes::CreatedService,
    "quote.approved" => Webhooks::Quotes::ApprovedService,
    "quote.voided" => Webhooks::Quotes::VoidedService,
    "subscription.canceled" => Webhooks::Subscriptions::CanceledService,
    "subscription.incomplete" => Webhooks::Subscriptions::IncompleteService,
    "subscription.terminated" => Webhooks::Subscriptions::TerminatedService,
    "subscription.started" => Webhooks::Subscriptions::StartedService,
    "subscription.termination_alert" => Webhooks::Subscriptions::TerminationAlertService,
    "subscription.trial_ended" => Webhooks::Subscriptions::TrialEndedService,
    "subscription.updated" => Webhooks::Subscriptions::UpdatedService,
    "subscription.usage_threshold_reached" => Webhooks::Subscriptions::UsageThresholdsReachedService,
    "wallet.created" => Webhooks::Wallets::CreatedService,
    "wallet.updated" => Webhooks::Wallets::UpdatedService,
    "wallet.terminated" => Webhooks::Wallets::TerminatedService,
    "wallet.depleted_ongoing_balance" => Webhooks::Wallets::DepletedOngoingBalanceService,
    "wallet_transaction.created" => Webhooks::WalletTransactions::CreatedService,
    "wallet_transaction.updated" => Webhooks::WalletTransactions::UpdatedService,
    "wallet_transaction.payment_failure" => Webhooks::PaymentProviders::WalletTransactionPaymentFailureService,
    "wallet_transaction.payment_failure_after_settlement" => Webhooks::WalletTransactions::PaymentFailureAfterSettlementService
  }.freeze

  HIGH_PRIORITY_WEBHOOK_TYPES = %w[
    alert.triggered
    alert.resolved
    subscription.usage_threshold_reached
    wallet.depleted_ongoing_balance
  ].freeze

  def self.queue_for(webhook_type = nil)
    if HIGH_PRIORITY_WEBHOOK_TYPES.include?(webhook_type) && ActiveModel::Type::Boolean.new.cast(ENV["SIDEKIQ_WEBHOOK_ALERT"])
      :webhook_alert_worker
    elsif ActiveModel::Type::Boolean.new.cast(ENV["SIDEKIQ_WEBHOOK"])
      HIGH_PRIORITY_WEBHOOK_TYPES.include?(webhook_type) ? :webhook_worker_high_priority : :webhook_worker
    else
      :webhook
    end
  end

  # This is a placeholder object to know which arguments were provided.
  UNDEFINED = Object.new.freeze
  private_constant :UNDEFINED

  # Override the default perform_later to avoid creating webhooks if no webhook endpoints are present.
  #
  # This will prevent enqueueing jobs only to return early from the jobs. Same for a deactivated organization.
  def self.perform_later(webhook_type, object, options = UNDEFINED, webhook_id = UNDEFINED)
    if webhook_id.nil? || webhook_id == UNDEFINED
      organization = object.organization
      return if organization.billing_paused? || organization.webhook_endpoints.none?
    end

    args = [webhook_type, object, options, webhook_id].filter { |arg| arg != UNDEFINED }
    super(*args)
  end

  def perform(webhook_type, object, options = {}, webhook_id = nil)
    raise(UnknownWebhookTypeError, webhook_type.to_s) unless WEBHOOK_SERVICES.include?(webhook_type)

    # NOTE: This condition is only temporary to handle enqueued jobs
    # TODO: Remove this condition after queued jobs are processed
    if webhook_id
      SendHttpWebhookJob.perform_later(Webhook.find(webhook_id))
      return
    end

    WEBHOOK_SERVICES.fetch(webhook_type).new(object:, options:).call
  end
end
