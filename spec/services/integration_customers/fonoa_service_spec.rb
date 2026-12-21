# frozen_string_literal: true

require "rails_helper"

RSpec.describe IntegrationCustomers::FonoaService do
  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let_it_be(:integration) { create(:fonoa_integration, organization:) }

  describe "#create" do
    subject(:result) { described_class.new(subsidiary_id: nil, integration:, customer:).create }

    it "stores the link without calling Fonoa" do
      expect { result }.to change(IntegrationCustomers::FonoaCustomer, :count).by(1)

      expect(result).to be_success
      expect(result.integration_customer).to have_attributes(
        type: "IntegrationCustomers::FonoaCustomer",
        organization_id: organization.id,
        integration_id: integration.id,
        customer_id: customer.id,
        external_customer_id: nil,
        category: "tax",
        sync_with_provider: true
      )
      expect(a_request(:any, /.*/)).not_to have_been_made
    end

    context "when the customer has an Anrok link" do
      before { create(:anrok_customer, customer:) }

      it "refuses the Fonoa link" do
        expect { result }.to raise_error(ActiveRecord::RecordInvalid) { |error|
          expect(error.record.errors[:type]).to eq(["tax_integration_exists"])
        }
        expect(IntegrationCustomers::FonoaCustomer.count).to eq(0)
      end
    end
  end
end
