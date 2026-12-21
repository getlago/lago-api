# frozen_string_literal: true

require "rails_helper"

RSpec.describe IntegrationCustomers::DestroyService do
  subject(:destroy_service) { described_class.new(integration_customer:) }

  let(:integration) { create(:netsuite_integration, organization:) }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:membership) { create(:membership) }
  let_it_be(:customer) { create(:customer, organization:) }

  describe "#call" do
    before { integration_customer }

    context "when integration customer is present" do
      let(:integration_customer) { create(:netsuite_customer, integration:, customer:) }

      it "destroys the integration customer" do
        expect { destroy_service.call }
          .to change(IntegrationCustomers::BaseCustomer, :count).by(-1)
      end

      it "returns the integration customer" do
        result = destroy_service.call

        expect(result).to be_success
        expect(result.integration_customer).to eq(integration_customer)
      end
    end

    context "when integration customer is not found" do
      let(:integration_customer) { nil }

      it "returns an error" do
        result = destroy_service.call

        expect(result).not_to be_success
        expect(result.error.error_code).to eq("integration_customer_not_found")
      end
    end

    context "when billing objects route to the connection" do
      let(:integration_customer) { create(:netsuite_customer, integration:, customer:) }
      let(:subscription) { create(:subscription, customer:, organization:) }

      before do
        create(:billing_object_connection, owner: subscription, organization:,
          category: "accounting", behavior: "specific", integration_customer:)
      end

      it "destroys the override rows along with the connection" do
        expect { destroy_service.call }.to change(BillingObjectConnection, :count).by(-1)
      end

      it "does not raise on the foreign key" do
        expect { destroy_service.call }.not_to raise_error
      end
    end

    context "when an invoice connection references the connection" do
      let(:integration_customer) { create(:netsuite_customer, integration:, customer:) }
      let(:invoice) { create(:invoice, customer:, organization:) }
      let(:invoice_connection) do
        create(:invoice_connection, invoice:, organization:, category: "accounting",
          payment_provider_customer: nil, integration_customer:)
      end

      before { invoice_connection }

      it "keeps the invoice connection and clears its reference" do
        result = destroy_service.call

        expect(result).to be_success
        expect(invoice_connection.reload).to have_attributes(
          integration_customer_id: nil,
          category: "accounting",
          invoice_id: invoice.id
        )
      end
    end
  end
end
