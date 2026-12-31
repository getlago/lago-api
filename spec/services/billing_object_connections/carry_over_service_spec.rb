# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillingObjectConnections::CarryOverService do
  subject(:result) { described_class.call(from: source, to: target, params:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:source) { create(:subscription, customer:, organization:) }
  let(:target) { create(:subscription, customer:, organization:, previous_subscription: source) }
  let(:params) { {} }

  let(:gocardless) { create(:gocardless_customer, customer:, organization:) }
  let(:netsuite) { create(:netsuite_customer, customer:, organization:) }

  before do
    create(:billing_object_connection, owner: source, organization:, category: :payment,
      behavior: :specific, payment_provider_customer: gocardless)
    create(:billing_object_connection, owner: source, organization:, category: :accounting,
      behavior: :specific, integration_customer: netsuite)
    create(:billing_object_connection, owner: source, organization:, category: :tax, behavior: :skip)
  end

  describe "#call" do
    it "copies the overrides of the source onto the target" do
      expect(result).to be_success
      expect(target.billing_object_connections.reload).to match_array([
        have_attributes(organization_id: organization.id, category: "payment", behavior: "specific",
          payment_provider_customer_id: gocardless.id, integration_customer_id: nil),
        have_attributes(organization_id: organization.id, category: "accounting", behavior: "specific",
          payment_provider_customer_id: nil, integration_customer_id: netsuite.id),
        have_attributes(organization_id: organization.id, category: "tax", behavior: "skip",
          payment_provider_customer_id: nil, integration_customer_id: nil)
      ])
      expect(result.billing_object_connections).to match_array(target.billing_object_connections)
      expect(source.billing_object_connections.count).to eq(3)
    end

    context "when the pinned provider customer was deleted" do
      before { gocardless.discard! }

      it "copies the override as is, so it still falls back to the customer default" do
        expect(result).to be_success
        expect(target.billing_object_connections.reload.find_by(category: :payment))
          .to have_attributes(behavior: "specific", payment_provider_customer_id: gocardless.id)
      end
    end

    context "when params provide connections" do
      let(:params) { {connections: {payment: {behavior: "inherit"}}} }

      it "copies nothing" do
        expect(result).to be_success
        expect(result.billing_object_connections).to be_empty
        expect(target.billing_object_connections.reload).to be_empty
      end
    end

    context "when the source has no override" do
      before { source.billing_object_connections.delete_all }

      it "copies nothing" do
        expect(result).to be_success
        expect(target.billing_object_connections.reload).to be_empty
      end
    end
  end
end
