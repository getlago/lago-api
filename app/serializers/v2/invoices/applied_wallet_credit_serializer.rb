# frozen_string_literal: true

module V2
  module Invoices
    class AppliedWalletCreditSerializer < ModelSerializer
      include WalletCredits

      def serialize
        {
          lago_wallet_id: model.wallet_id,
          contract_wallet_code: model.code,
          tax_application: model.tax_application,
          free_credit_amount: credits(model.total_amount_cents - model.purchased_amount_cents, model.currency),
          purchased_credit_amount: credits(model.purchased_amount_cents, model.currency),
          total_credit_amount: credits(model.total_amount_cents, model.currency)
        }
      end
    end
  end
end
