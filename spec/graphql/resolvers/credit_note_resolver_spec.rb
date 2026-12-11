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
  end

  context "with accounting integrations" do
    let(:query) do
      <<~GQL
        query($creditNoteId: ID!) {
          creditNote(id: $creditNoteId) {
            externalIntegrationId
          }
        }
      GQL
    end
    let(:link_ids) { [SecureRandom.uuid, SecureRandom.uuid].sort }
    let(:netsuite_customer) { create(:netsuite_customer, id: link_ids.last, customer:) }
    let(:xero_customer) { create(:xero_customer, id: link_ids.first, customer:, is_default: false) }

    before do
      create(:integration_resource, integration: netsuite_customer.integration, syncable: credit_note, resource_type: :credit_note, external_id: "netsuite-id")
      create(:integration_resource, integration: xero_customer.integration, syncable: credit_note, resource_type: :credit_note, external_id: "xero-id")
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

    it "returns the external id of the customer's first connection" do
      expect(execute_credit_note_query.dig("data", "creditNote")).to eq("externalIntegrationId" => "xero-id")
    end

    context "with multi_connection" do
      before { membership.organization.enable_feature_flag!(:multi_connection) }

      it "returns the external id of the customer's default connection" do
        expect(execute_credit_note_query.dig("data", "creditNote")).to eq("externalIntegrationId" => "netsuite-id")
      end

      context "when the invoice snapshotted the xero connection" do
        before { create(:invoice_connection, invoice:, category: :accounting, payment_provider_customer: nil, integration_customer: xero_customer) }

        it "returns the external id of the credit note in the snapshotted connection" do
          expect(execute_credit_note_query.dig("data", "creditNote")).to eq("externalIntegrationId" => "xero-id")
        end
      end
    end
  end
end
