# frozen_string_literal: true

require "rails_helper"

RSpec.describe Types::CatalogWallets::CreditAllocations::Object do
  # The type the API exposes, under the owner-free name shared with contract wallets.
  subject(:exposed_type) { LagoApiSchema.get_type("WalletCreditAllocation") }

  it "has the expected fields with correct types" do
    expect(exposed_type).to eq(described_class)
    expect(exposed_type.fields.keys).to match_array(
      %w[
        id walletId code trigger productCode productFilterCode creditAmount thresholdCredits purchaseAmountCents
        invoiceRequiresSuccessfulPayment billingCycles priority currency createdAt updatedAt
      ]
    )
    expect(exposed_type).to have_field(:id).of_type("ID!")
    expect(exposed_type).to have_field(:wallet_id).of_type("ID!")
    expect(exposed_type).to have_field(:code).of_type("String!")
    expect(exposed_type).to have_field(:trigger).of_type("WalletCreditAllocationTriggerEnum!")
    expect(exposed_type).to have_field(:product_code).of_type("String")
    expect(exposed_type).to have_field(:product_filter_code).of_type("String")
    expect(exposed_type).to have_field(:credit_amount).of_type("String!")
    expect(exposed_type).to have_field(:threshold_credits).of_type("String")
    expect(exposed_type).to have_field(:purchase_amount_cents).of_type("BigInt")
    expect(exposed_type).to have_field(:invoice_requires_successful_payment).of_type("Boolean")
    expect(exposed_type).to have_field(:billing_cycles).of_type("Int")
    expect(exposed_type).to have_field(:priority).of_type("Int!")
    expect(exposed_type).to have_field(:currency).of_type("CurrencyEnum!")
    expect(exposed_type).to have_field(:created_at).of_type("ISO8601DateTime!")
    expect(exposed_type).to have_field(:updated_at).of_type("ISO8601DateTime!")
  end
end
