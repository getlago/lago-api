# frozen_string_literal: true

module V2
  class ContractWalletTransactionSerializer < ModelSerializer
    timestamps :settled_at, :failed_at, :created_at, :updated_at

    expandable :metadata, serializer: ::V1::MetadataSerializer

    PRELOADS = [{catalog_wallet: :contract}, :credit_allocation].freeze

    def serialize
      {
        lago_id: model.id,
        external_id: model.external_id,
        lago_wallet_id: model.catalog_wallet_id,
        wallet_code: model.catalog_wallet.code,
        lago_invoice_id: model.invoice_id,
        purchase_order_number: model.catalog_wallet.contract&.purchase_order_number,
        lago_credit_allocation_id: model.credit_allocation_id,
        credit_allocation_code: model.credit_allocation&.code,
        direction: model.direction,
        status: model.status,
        reason: model.reason,
        allocation_type: model.allocation_type,
        currency: model.catalog_wallet.currency,
        purchase_amount_cents: model.purchase_amount_cents,
        credit_amount_cents: model.credit_amount_cents,
        credit_amount: credit_amount(model.credit_amount_cents),
        remaining_credit_amount_cents: model.remaining_credit_amount_cents,
        remaining_credit_amount: model.remaining_credit_amount_cents&.then { credit_amount(it) },
        priority: model.inbound? ? model.priority : nil
      }
    end

    private

    def credit_amount(cents)
      Money.from_cents(cents, model.catalog_wallet.currency).format(symbol: false, thousands_separator: "", decimal_mark: ".", ignore_defaults: true)
    end
  end
end
