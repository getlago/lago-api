# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::StripeInvoicingIntegration do
  subject(:integration) { build(:stripe_invoicing_integration, organization:, stripe_provider: connection) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:stripe_provider) { create(:stripe_provider, organization:) }

  let(:connection) { stripe_provider }

  describe "Scopes" do
    describe ".for_payment_provider" do
      let(:other_connection) { create(:stripe_provider, organization:) }
      let(:other_integration) { create(:stripe_invoicing_integration, organization:, stripe_provider: other_connection) }

      before do
        integration.save!
        other_integration
      end

      it "returns the row of that connection only" do
        expect(described_class.for_payment_provider(stripe_provider)).to eq([integration])
        expect(described_class.for_payment_provider(other_connection)).to eq([other_integration])
      end
    end
  end

  describe "validations" do
    it { is_expected.to validate_presence_of(:payment_provider_id) }
  end

  describe "#stripe_provider" do
    it "returns the connection stored by its id" do
      expect(integration.payment_provider_id).to eq(stripe_provider.id)
      expect(integration.stripe_provider).to eq(stripe_provider)
    end

    context "when the id is a connection of another organization" do
      let(:connection) { create(:stripe_provider, organization: create(:organization)) }

      it "returns nil" do
        expect(integration.stripe_provider).to be_nil
      end
    end
  end
end
