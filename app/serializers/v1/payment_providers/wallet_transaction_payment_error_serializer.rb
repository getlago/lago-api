# frozen_string_literal: true

module V1
  module PaymentProviders
    class WalletTransactionPaymentErrorSerializer < ModelSerializer
      alias_method :wallet_transaction, :model

      def serialize
        {
          lago_wallet_transaction_id: wallet_transaction.id,
          lago_customer_id: customer.id,
          external_customer_id: customer.external_id,
          provider_customer_id: options[:provider_customer_id],
          payment_provider:,
          payment_provider_code:,
          provider_error: options[:provider_error]
        }
      end

      private

      # The failure comes from a payment of the top-up invoice, collected through its payment connection.
      def payment_provider
        invoice ? invoice.payment_provider_type : customer.payment_provider
      end

      def payment_provider_code
        invoice ? invoice.payment_provider&.code : customer.payment_provider_code
      end

      def invoice
        wallet_transaction.invoice
      end

      def customer
        wallet_transaction.wallet.customer
      end
    end
  end
end
