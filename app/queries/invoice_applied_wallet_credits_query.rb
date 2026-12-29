# frozen_string_literal: true

class InvoiceAppliedWalletCreditsQuery < BaseQuery
  Result = BaseResult[:applied_wallet_credits]
  WalletCredit = Data.define(:wallet_id, :code, :tax_application, :currency, :purchased_amount_cents, :total_amount_cents)

  def initialize(invoice:)
    @invoice = invoice
    super(organization: invoice.organization_id)
  end

  def call
    result.applied_wallet_credits = wallet_credits.map { WalletCredit.new(*it) }
    result
  end

  private

  attr_reader :invoice

  def wallet_credits
    debits = CatalogWalletTransaction.where(organization:, invoice:).outbound.settled.invoice_application
    wallet_columns = %w[catalog_wallets.id catalog_wallets.code catalog_wallets.tax_application catalog_wallets.currency]

    CatalogWalletConsumption
      .where(organization:, outbound_transaction_id: debits.select(:id))
      .joins(inbound_transaction: :catalog_wallet)
      .where(catalog_wallet_transactions: {organization_id: organization, direction: :inbound}, catalog_wallets: {organization_id: organization})
      .group(*wallet_columns)
      .order("catalog_wallets.id")
      .pluck(
        *wallet_columns,
        Arel.sql("COALESCE(SUM(catalog_wallet_consumptions.credit_amount_cents) FILTER (WHERE catalog_wallet_transactions.purchase_amount_cents > 0), 0)"),
        Arel.sql("SUM(catalog_wallet_consumptions.credit_amount_cents)")
      )
  end
end
