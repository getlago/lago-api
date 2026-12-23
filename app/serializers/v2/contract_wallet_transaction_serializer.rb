# frozen_string_literal: true

module V2
  class ContractWalletTransactionSerializer < ModelSerializer
    include WalletCredits

    timestamps :settled_at, :failed_at, :created_at, :updated_at

    expandable :metadata, serializer: ::V1::MetadataSerializer, webhooks: true

    PRELOADS = [{catalog_wallet: %i[contract customer]}, :credit_allocation, :invoice].freeze

    def serialize
      {
        lago_id: model.id,
        external_id: model.external_id,
        lago_wallet_id: model.catalog_wallet_id,
        wallet_code: wallet.code,
        lago_contract_id: wallet.contract_id,
        external_contract_id: wallet.contract.external_id,
        contract_code: wallet.contract.code,
        external_customer_id: wallet.customer.external_id,
        lago_invoice_id:,
        purchase_order_number: wallet.contract.purchase_order_number,
        lago_credit_allocation_id: model.credit_allocation_id,
        credit_allocation_code: model.credit_allocation&.code,
        direction: model.direction,
        status: model.status,
        reason: model.reason,
        allocation_type: model.allocation_type,
        currency:,
        purchase_amount_cents: model.purchase_amount_cents,
        invoice_requires_successful_payment: model.invoice_requires_successful_payment,
        credit_amount_cents: model.credit_amount_cents,
        credit_amount: credits(model.credit_amount_cents, currency),
        remaining_credit_amount_cents: model.remaining_credit_amount_cents,
        remaining_credit_amount: model.remaining_credit_amount_cents&.then { credits(it, currency) },
        priority: model.spending_priority
      }
    end

    private

    def wallet = model.catalog_wallet

    def currency = wallet.currency

    # A debit is recorded while the invoice is still generating. Purchase invoices can stay hidden.
    def lago_invoice_id
      model.invoice_id if model.invoice_application? || model.invoice&.visible?
    end
  end
end
