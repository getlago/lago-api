# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::Invoices::RetryPayment do
  let(:required_permission) { "invoices:update" }
  let(:gocardless_payment_provider) { create(:gocardless_provider, organization:) }
  let(:gocardless_customer) { create(:gocardless_customer, customer:) }
  let(:user) { membership.user }
  let(:invoice) do
    create(
      :invoice,
      organization:,
      customer:,
      status: "finalized",
      payment_status: "failed",
      ready_for_payment_processing: true
    )
  end
  let(:mutation) do
    <<-GQL
      mutation($input: RetryInvoicePaymentInput!) {
        retryInvoicePayment(input: $input) {
          id
          paymentStatus
        }
      }
    GQL
  end

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:user) { create_default(:user) }
  let_it_be(:membership) { create_default(:membership) }
  let_it_be(:customer) { create_default(:customer, organization:, payment_provider: "gocardless") }

  before do
    gocardless_payment_provider
    gocardless_customer
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "invoices:update"

  context "with valid preconditions" do
    it "returns the invoice after payment retry" do
      result = execute_graphql(
        current_organization: organization,
        current_user: user,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {id: invoice.id}
        }
      )

      data = result["data"]["retryInvoicePayment"]

      expect(data["id"]).to eq(invoice.id)
    end

    it "returns the invoice after payment retry with dedicated payment method" do
      result = execute_graphql(
        current_organization: organization,
        current_user: user,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            id: invoice.id,
            paymentMethod: {paymentMethodType: "manual"}
          }
        }
      )

      data = result["data"]["retryInvoicePayment"]

      expect(data["id"]).to eq(invoice.id)
    end

    context "with a connection code" do
      before { allow(Invoices::Payments::RetryService).to receive(:call).and_call_original }

      it "retries the payment through that connection" do
        execute_graphql(
          current_organization: organization,
          current_user: user,
          permissions: required_permission,
          query: mutation,
          variables: {
            input: {id: invoice.id, connectionCode: "gocardless_eu"}
          }
        )

        expect(Invoices::Payments::RetryService).to have_received(:call)
          .with(invoice:, payment_method_params: nil, connection_code: "gocardless_eu")
      end
    end
  end
end
