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

  context "with integrationss" do
    let(:query) do
      <<~GQL
        query($creditNoteId: ID!) {
          creditNote(id: $creditNoteId) {
            externalIntegrationId
            taxProviderId
          }
        }
      GQL
    end
    let(:link_ids) { [SecureRandom.uuid, SecureRandom.uuid].sort }
    let(:created_at) { Time.zone.now }
    let(:netsuite_customer) { create(:netsuite_customer, id: link_ids.last, customer:, created_at:) }
    let(:xero_customer) { create(:xero_customer, id: link_ids.first, customer:, is_default: false, created_at:) }
    let(:anrok_customer) { create(:anrok_customer, customer:) }
    # Only one tax connection passes validation until several are allowed per customer.
    let(:avalara_customer) { build(:avalara_customer, customer:, is_default: false).tap { it.save!(validate: false) } }

    before do
      create(:integration_resource, integration: netsuite_customer.integration, syncable: credit_note, resource_type: :credit_note, external_id: "netsuite-id")
      create(:integration_resource, integration: xero_customer.integration, syncable: credit_note, resource_type: :credit_note, external_id: "xero-id")

      create(:integration_resource, integration: anrok_customer.integration, syncable: credit_note, resource_type: :credit_note, external_id: "anrok-id")
      create(:integration_resource, integration: avalara_customer.integration, syncable: credit_note, resource_type: :credit_note, external_id: "avalara-id")
    end

    def execute_credit_note_query
      execute_graphql(
        current_user: membership.user,
        current_organization: customer.organization,
        permissions: required_permission,
        query:,
        variables: {creditNoteId: credit_note.id}
      )
    end

    it "returns the external id of the customer's first connections" do
      expect(execute_credit_note_query.dig("data", "creditNote")).to eq(
        "externalIntegrationId" => "xero-id",
        "taxProviderId" => "anrok-id"
      )
    end

    context "with multi_connection" do
      before { membership.organization.enable_feature_flag!(:multi_connection) }

      it "returns no external id when the invoice has no snapshot" do
        expect(execute_credit_note_query.dig("data", "creditNote")).to eq("externalIntegrationId" => nil)
      end

      context "when the invoice snapshotted the xero connection" do
        before { create(:invoice_connection, invoice:, category: :accounting, payment_provider_customer: nil, integration_customer: xero_customer) }

        it "returns the external id of the credit note in the snapshotted connection" do
          expect(execute_credit_note_query.dig("data", "creditNote")).to eq("externalIntegrationId" => "xero-id")
        end
      end

      context "when the invoice snapshotted a QuickBooks connection" do
        let(:query) do
          <<~GQL
            query($creditNoteId: ID!) {
              creditNote(id: $creditNoteId) {
                integrationSyncable
              }
            }
          GQL
        end
        let(:credit_note) do
          create(:credit_note, customer:, invoice:, credit_amount_cents: 0, offset_amount_cents: 0, refund_amount_cents: 100)
        end
        let(:quickbooks_integration) { create(:quickbooks_integration, organization: membership.organization, sync_credit_notes: true) }
        # The NetSuite default comes first by id, so the customer's first accounting link is not QuickBooks.
        let(:link_ids) { [SecureRandom.uuid, SecureRandom.uuid].sort }

        before do
          membership.organization.enable_feature_flag!(:multi_connection)
          create(:netsuite_customer, id: link_ids.first, customer:, integration: create(:netsuite_integration, organization: membership.organization, sync_credit_notes: true))
          quickbooks_customer = create(:quickbooks_customer, id: link_ids.last, customer:, integration: quickbooks_integration, is_default: false)
          create(:invoice_connection, invoice:, category: :accounting, payment_provider_customer: nil, integration_customer: quickbooks_customer)
          create(:integration_resource, integration: quickbooks_integration, syncable: credit_note, resource_type: :credit_note)
        end

        it "expects the QuickBooks resources of the snapshotted connection, not the customer default" do
          result = execute_graphql(
            current_user: membership.user,
            current_organization: customer.organization,
            permissions: required_permission,
            query:,
            variables: {creditNoteId: credit_note.id}
          )

          # The refund receipt QuickBooks expects for a refunded credit note is missing.
          expect(result.dig("data", "creditNote")).to eq("integrationSyncable" => true)
        end
      end

      context "when the invoice snapshotted the avalara connection" do
        before do
          membership.organization.enable_feature_flag!(:multi_connection)
          create(:invoice_connection, invoice:, category: :tax, payment_provider_customer: nil, integration_customer: avalara_customer)
        end

        it "returns the external id of the credit note in the snapshotted connection" do
          expect(execute_credit_note_query.dig("data", "creditNote")).to eq("taxProviderId" => "avalara-id")
        end
      end
    end
  end
end
