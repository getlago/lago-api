# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::CreditNoteResolver do
  let(:required_permission) { "credit_notes:view" }
  let(:query) do
    <<-GQL
      query($creditNoteId: ID!) {
        creditNote(id: $creditNoteId) {
          id
          number
          creditStatus
          reason
          currency
          totalAmountCents
          creditAmountCents
          balanceAmountCents
          totalAmountCents
          taxesAmountCents
          subTotalExcludingTaxesAmountCents
          couponsAdjustmentAmountCents
          walletCreditBeforeTaxAdjustmentAmountCents
          createdAt
          updatedAt
          voidedAt
          refundedAt
          fileUrl
          invoice { id number }
          items {
            id
            amountCents
            amountCurrency
            createdAt
            fee { id amountCents itemType itemCode itemName }
          }
          appliedTaxes {
            taxCode
            taxName
            taxRate
            taxDescription
            amountCents
            amountCurrency
          }
        }
      }
    GQL
  end

  let(:membership) { create(:membership) }

  let(:customer) { create(:customer, organization: membership.organization) }
  let(:invoice) { create(:invoice, organization: membership.organization, customer:) }
  let(:credit_note) { create(:credit_note, customer:, invoice:) }

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "credit_notes:view"

  it "returns a single credit note" do
    result = execute_graphql(
      current_user: membership.user,
      current_organization: customer.organization,
      permissions: required_permission,
      query:,
      variables: {
        creditNoteId: credit_note.id
      }
    )

    credit_note_response = result["data"]["creditNote"]

    expect(credit_note_response["id"]).to eq(credit_note.id)
    expect(credit_note_response["walletCreditBeforeTaxAdjustmentAmountCents"]).to eq("0")
  end

  context "when the wallet paid before tax" do
    let(:invoice) do
      create(:invoice, organization: membership.organization, customer:, invoice_type: :contract,
        fees_amount_cents: 100, prepaid_credit_before_tax_amount_cents: 50)
    end
    let(:fee) { create(:product_fee, invoice:, subscription: nil, amount_cents: 100, precise_wallet_coverage_before_tax_amount_cents: 50) }
    let(:credit_note) { create(:credit_note, customer:, invoice:, credit_amount_cents: 25, total_amount_cents: 25, taxes_amount_cents: 0) }

    before { create(:credit_note_item, credit_note:, fee:, amount_cents: 50, precise_amount_cents: 50) }

    it "returns the wallet share separately from coupons" do
      result = execute_graphql(current_user: membership.user, current_organization: customer.organization,
        permissions: required_permission, query:, variables: {creditNoteId: credit_note.id})

      expect(result.dig("data", "creditNote")).to include(
        "walletCreditBeforeTaxAdjustmentAmountCents" => "25", # Half of the 50 cents paid by the wallet.
        "couponsAdjustmentAmountCents" => "0",
        "subTotalExcludingTaxesAmountCents" => "25"
      )
    end
  end
end
