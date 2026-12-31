# frozen_string_literal: true

module Subscriptions
  module ActivationRules
    # Gives back the coupons, credit notes and wallet credits used by a gated invoice that was closed.
    # The recredit jobs are not idempotent: the caller checks under the subscription lock that it runs once.
    class RecreditInvoiceService < BaseService
      Result = BaseResult

      def initialize(invoice:)
        @invoice = invoice
        super
      end

      def call
        invoice.credits.coupon_kind.find_each do |credit|
          AppliedCoupons::RecreditJob.perform_after_commit(credit)
        end

        invoice.credits.credit_note_kind.find_each do |credit|
          CreditNotes::RecreditJob.perform_after_commit(credit)
        end

        invoice.wallet_transactions.outbound.find_each do |wallet_transaction|
          WalletTransactions::RecreditJob.perform_after_commit(wallet_transaction)
        end

        result
      end

      private

      attr_reader :invoice
    end
  end
end
