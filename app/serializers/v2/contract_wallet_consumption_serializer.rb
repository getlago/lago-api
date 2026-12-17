# frozen_string_literal: true

module V2
  class ContractWalletConsumptionSerializer < ModelSerializer
    include WalletCredits

    timestamps :created_at, :updated_at

    PRELOADS = [:outbound_transaction, {inbound_transaction: :catalog_wallet}].freeze

    def serialize
      {
        lago_id: model.id,
        lago_wallet_id: wallet.id,
        wallet_code: wallet.code,
        lago_inbound_wallet_transaction_id: model.inbound_transaction_id,
        lago_outbound_wallet_transaction_id: model.outbound_transaction_id,
        lago_fee_id: model.fee_id,
        lago_invoice_id: model.outbound_transaction.invoice_id,
        currency: wallet.currency,
        credit_amount_cents: model.credit_amount_cents,
        credit_amount: credits(model.credit_amount_cents, wallet.currency)
      }
    end

    private

    def wallet = model.inbound_transaction.catalog_wallet
  end
end
