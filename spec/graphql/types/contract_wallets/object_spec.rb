# frozen_string_literal: true

require "rails_helper"

RSpec.describe Types::ContractWallets::Object do
  subject { described_class }

  it "has the expected fields with correct types" do
    expect(subject.fields.keys).to match_array(
      %w[
        id code invoiceDisplayName name currency priority taxApplication topUpMaxAmountCents topUpMinAmountCents
        metadata scope taxes createdAt updatedAt balanceCents ongoingBalanceCents contract
      ]
    )
    expect(subject).to have_field(:id).of_type("ID!")
    expect(subject).to have_field(:code).of_type("String!")
    expect(subject).to have_field(:invoice_display_name).of_type("String")
    expect(subject).to have_field(:name).of_type("String")
    expect(subject).to have_field(:currency).of_type("CurrencyEnum!")
    expect(subject).to have_field(:priority).of_type("Int!")
    expect(subject).to have_field(:tax_application).of_type("WalletTaxApplicationEnum!")
    expect(subject).to have_field(:top_up_max_amount_cents).of_type("BigInt")
    expect(subject).to have_field(:top_up_min_amount_cents).of_type("BigInt")
    expect(subject).to have_field(:metadata).of_type("[ItemMetadata!]")
    expect(subject).to have_field(:scope).of_type("[WalletScope!]!")
    expect(subject).to have_field(:taxes).of_type("[Tax!]!")
    expect(subject).to have_field(:created_at).of_type("ISO8601DateTime!")
    expect(subject).to have_field(:updated_at).of_type("ISO8601DateTime!")
    expect(subject).to have_field(:balance_cents).of_type("BigInt!")
    expect(subject).to have_field(:ongoing_balance_cents).of_type("BigInt!")
    expect(subject).to have_field(:contract).of_type("Contract!")
  end
end
