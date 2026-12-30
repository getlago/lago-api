# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::DestroyService do
  subject(:destroy_service) { described_class.new(payment_provider) }

  include_context "with mocked security logger"

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:membership) { create(:membership) }

  let(:payment_provider) { create(:stripe_provider, organization:) }

  describe ".destroy" do
    before { payment_provider }

    it "destroys the payment_provider" do
      expect { destroy_service.call }
        .to change(PaymentProviders::BaseProvider, :count).by(-1)
    end

    it_behaves_like "produces a security log", "integration.deleted" do
      before { destroy_service.call }
    end

    context "with attached payment provider customers" do
      let(:customer) do
        create(:customer, organization:, payment_provider: "stripe", payment_provider_code: payment_provider.code, updated_at: 1.day.ago)
      end
      let(:payment_provider_customer) { create(:stripe_customer, customer:, organization:, payment_provider:) }

      before { payment_provider_customer }

      it "soft deletes the payment provider customers" do
        expect { destroy_service.call }
          .to change { payment_provider_customer.reload.discarded? }.from(false).to(true)
      end

      it "keeps the payment provider association on the customers" do
        destroy_service.call

        expect(payment_provider_customer.reload.payment_provider_id).to eq(payment_provider.id)
      end

      it "detaches the provider from the customers" do
        freeze_time do
          expect { destroy_service.call }
            .to change { customer.reload.payment_provider }.from("stripe").to(nil)
            .and change(customer, :payment_provider_code).from(payment_provider.code).to(nil)
            .and change(customer, :updated_at).to(Time.current)
        end
      end

      it "bumps updated_at on the payment provider customers" do
        expect { destroy_service.call }
          .to change { payment_provider_customer.reload.updated_at }
      end
    end

    context "when an agent storefront uses the Stripe connection" do
      before { create(:agent_storefront_integration, organization:, stripe_provider: payment_provider) }

      it "returns an error and keeps the payment provider" do
        result = destroy_service.call

        expect(result).not_to be_success
        expect(result.error.code).to eq("payment_provider_used_by_agent_storefront")
        expect(payment_provider.reload).not_to be_discarded
      end

      it "deletes it when forced" do
        expect(described_class.call(payment_provider, force: true)).to be_success
        expect(payment_provider.reload).to be_discarded
      end
    end

    context "with a Stripe invoicing integration" do
      let(:integration) { create(:stripe_invoicing_integration, organization:, stripe_provider: payment_provider) }
      let(:other_connection) { create(:stripe_provider, organization:) }
      let(:other_integration) { create(:stripe_invoicing_integration, organization:, stripe_provider: other_connection) }
      let(:other_mapping) { create(:stripe_mapping, integration: other_integration) }

      before do
        create(:stripe_mapping, integration:)
        create(:stripe_collection_mapping, integration:)
        create(:integration_item, integration:)
        other_mapping
      end

      it "destroys it with its mappings and items, and keeps the one of another connection" do
        expect(destroy_service.call).to be_success

        expect(payment_provider.reload).to be_discarded
        expect(Integrations::StripeInvoicingIntegration.all).to eq([other_integration])
        expect(IntegrationMappings::BaseMapping.all).to eq([other_mapping])
        expect(IntegrationCollectionMappings::BaseCollectionMapping.where(integration_id: integration.id)).to be_empty
        expect(IntegrationItem.where(integration_id: integration.id)).to be_empty
      end

      context "when the payment provider is not a Stripe connection" do
        let(:payment_provider) { create(:adyen_provider, organization:) }
        let(:integration) { create(:stripe_invoicing_integration, organization:) }

        it "keeps the invoicing integrations of the organization" do
          expect(destroy_service.call).to be_success

          expect(payment_provider.reload).to be_discarded
          expect(Integrations::StripeInvoicingIntegration.all).to match_array([integration, other_integration])
        end
      end
    end

    context "when payment provider is not found" do
      let(:payment_provider) { nil }

      it "returns an error" do
        result = destroy_service.call

        expect(result).not_to be_success
        expect(result.error.error_code).to eq("payment_provider_not_found")
      end
    end
  end
end
