# frozen_string_literal: true

module CatalogWallets
  module ThresholdTopUp
    class Eligibility
      PAUSE_AFTER_FAILURE = 1.hour

      delegate :contract, :customer, to: :wallet

      def initialize(wallet:)
        @wallet = wallet
      end

      def credit_allocation
        return @credit_allocation if defined?(@credit_allocation)

        @credit_allocation = wallet.credit_allocations.find_by(trigger: :ongoing_balance)
      end

      def live?
        contract.open_for_wallet_credit? &&
          !wallet.discarded? &&
          wallet.terminated_at.nil? &&
          wallet.last_ongoing_balance_sync_at? &&
          credit_allocation.present?
      end

      def due?
        return false if automatic_top_up_pending?
        return false if wallet.ongoing_balance_cents + pending_inbound_credit_cents > credit_allocation.threshold_amount_cents

        if paid?
          return false if partner_account_without_revenue_share?
          return false if paused?
          return false if tax_error?
          return false if credit_allocation.invoice_requires_successful_payment && cannot_be_charged?
        end

        true
      end

      private

      attr_reader :wallet

      def automatic_top_up_pending?
        wallet.transactions.pending.allocation_type_ongoing_balance.exists?
      end

      def pending_inbound_credit_cents
        wallet.transactions.inbound.pending.sum(:credit_amount_cents)
      end

      def paid?
        credit_allocation.purchase_amount_cents.positive?
      end

      def paused?
        last_failed_at = wallet.transactions.automatic_paid.failed.maximum(:failed_at)

        return false if last_failed_at.nil?

        if last_failed_at <= PAUSE_AFTER_FAILURE.ago
          false
        else
          !wallet.transactions.inbound.paid.settled.where(settled_at: last_failed_at..).exists?
        end
      end

      # Invoices::CreateGeneratingService refuses this customer's purchase invoice.
      def partner_account_without_revenue_share?
        customer.partner_account? && !customer.organization.revenue_share_enabled?
      end

      def tax_error?
        customer.error_details.tax_error.exists?
      end

      # Copies the customer side of Invoices::Payments::CreateService: #call_async stops without the customer's
      # own provider, even when FindService would find the organization's only one, then #should_process_payment?
      def cannot_be_charged?
        return true if customer.partner_account?
        return true if customer.payment_provider.blank?

        provider = PaymentProviders::FindService.call(
          organization_id: customer.organization_id,
          code: customer.payment_provider_code,
          payment_provider_type: customer.payment_provider
        ).payment_provider
        return true if provider.nil?

        provider_customer = customer.payment_provider_customers.find_by(payment_provider_id: provider.id)
        payment_method = customer.default_payment_method
        return true if stripe_shared_payment_token_only?(provider_customer) && !payment_method&.shared_payment_token?

        provider_customer&.provider_customer_id.blank? || !(
          payment_method.present? ||
          provider_payment_method_pending_backfill?(provider_customer) ||
          stripe_customer_balance_only?(provider_customer)
        )
      end

      def stripe_shared_payment_token_only?(provider_customer)
        provider_customer.is_a?(PaymentProviderCustomers::StripeCustomer) &&
          provider_customer.shared_payment_token_only?
      end

      def stripe_customer_balance_only?(provider_customer)
        provider_customer.is_a?(PaymentProviderCustomers::StripeCustomer) &&
          provider_customer.provider_payment_methods == ["customer_balance"]
      end

      def provider_payment_method_pending_backfill?(provider_customer)
        legacy_id = provider_customer.legacy_provider_method_id
        legacy_id.present? &&
          provider_customer.payment_methods.with_discarded.where(provider_method_id: legacy_id).none?
      end
    end
  end
end
