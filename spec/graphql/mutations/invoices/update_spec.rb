# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::Invoices::Update do
  let(:required_permission) { "invoices:update" }
  let(:invoice) { create(:invoice, organization:) }
  let(:mutation) do
    <<~GQL
      mutation($input: UpdateInvoiceInput!) {
        updateInvoice(input: $input) {
          id
          paymentStatus
          metadata { id, key, value }
        }
      }
    GQL
  end

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:membership) { create_default(:membership) }

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "invoices:update"

  it "updates a invoice" do
    result = execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {
        input: {
          id: invoice.id,
          paymentStatus: "succeeded",
          metadata: [
            {
              key: "test-key",
              value: "value"
            }
          ]
        }
      }
    )

    result_data = result["data"]["updateInvoice"]

    expect(result_data["id"]).to be_present
    expect(result_data["paymentStatus"]).to eq("succeeded")
    expect(result_data["metadata"][0]["key"]).to eq("test-key")
  end

  context "when marking a credit purchase as failed" do
    let(:invoice) { create(:invoice, :credit_purchase, organization:, status: :finalized) }

    it "uses the same two arguments as existing purchase jobs" do
      expect do
        execute_graphql(
          current_user: membership.user,
          current_organization: organization,
          permissions: required_permission,
          query: mutation,
          variables: {input: {id: invoice.id, paymentStatus: "failed"}}
        )
      end.to have_enqueued_job(Invoices::ResolveCreditPurchasePaymentJob).with(invoice, :failed)
    end
  end

  context "when the invoice is a credit purchase hidden until its payment" do
    let(:invoice) { create(:invoice, :credit_purchase, :open, organization:) }

    it "returns a not found error without settling it" do
      result = nil
      expect do
        result = execute_graphql(
          current_user: membership.user,
          current_organization: organization,
          permissions: required_permission,
          query: mutation,
          variables: {input: {id: invoice.id, paymentStatus: "succeeded"}}
        )
      end.not_to change { invoice.reload.attributes }

      expect_graphql_error(result:, message: "Resource not found")
      expect(Invoices::ResolveCreditPurchasePaymentJob).not_to have_been_enqueued
    end
  end

  context "when invoice does not exists" do
    it "returns an error" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            id: "1234",
            paymentStatus: "succeeded"
          }
        }
      )

      expect_graphql_error(
        result:,
        message: "Resource not found"
      )
    end
  end

  context "when invoice is voided" do
    let(:invoice) { create(:invoice, :voided, organization:) }

    it "returns a method not allowed error and does not update the invoice" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            id: invoice.id,
            paymentStatus: "succeeded"
          }
        }
      )

      expect_graphql_error(
        result:,
        message: "Method Not Allowed"
      )
      expect(result["errors"].first["extensions"]["code"]).to eq("update_on_voided_invoice")
      expect(invoice.reload.payment_status).not_to eq("succeeded")
    end
  end

  context "when the database refuses a key that a concurrent update has just added" do
    let(:invoice) { create(:invoice, organization:, payment_status: :pending) }
    let(:invoice_metadata) { create(:invoice_metadata, invoice:, key: "test", value: "1") }

    before do
      # The concurrent request committed between the uniqueness check and the insert:
      # only the unique index can refuse the key.
      uniqueness_validator = Metadata::InvoiceMetadata.validators_on(:key)
        .find { it.is_a?(ActiveRecord::Validations::UniquenessValidator) }
      allow(uniqueness_validator).to receive(:validate_each)
    end

    it "returns a validation error on key without updating the invoice" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            id: invoice.id,
            paymentStatus: "succeeded",
            metadata: [
              {id: invoice_metadata.id, key: "test", value: "1"},
              {key: "test", value: "2"}
            ]
          }
        }
      )

      expect_graphql_error(result:, message: "unprocessable_entity", details: {key: ["value_already_exist"]})
      expect(result["errors"].first["extensions"]).to include("status" => 422, "code" => "unprocessable_entity")
      expect(invoice.reload).to be_payment_pending
      expect(invoice.metadata.pluck(:key, :value)).to eq([["test", "1"]])
    end
  end
end
