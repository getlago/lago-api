# frozen_string_literal: true

require "rails_helper"

RSpec.describe Webhooks::Integrations::Taxes::ErrorService do
  subject(:webhook_service) { described_class.new(object: customer, options: webhook_options) }

  let(:customer) { create(:customer, organization:) }
  let(:organization) { create(:organization) }
  let(:webhook_options) do
    {
      provider_error: {message: "message", error_code: "code"}
    }
  end

  describe ".call" do
    it_behaves_like "creates webhook", "customer.tax_provider_error", "tax_provider_customer_error"

    context "when a credit purchase ran out of tax attempts" do
      let(:webhook_options) do
        {
          provider: "anrok",
          provider_code: "anrok_prod",
          provider_error: {message: "The tax provider could not be reached after several attempts.", error_code: "tax_provider_unavailable"}
        }
      end

      it "sends the provider and its error unchanged" do
        webhook_service.call

        expect(Webhook.order(created_at: :desc).first.payload).to eq(
          "webhook_type" => "customer.tax_provider_error",
          "object_type" => "tax_provider_customer_error",
          "organization_id" => organization.id,
          "tax_provider_customer_error" => {
            "lago_customer_id" => customer.id,
            "external_customer_id" => customer.external_id,
            "tax_provider" => "anrok",
            "tax_provider_code" => "anrok_prod",
            "provider_error" => {"message" => "The tax provider could not be reached after several attempts.", "error_code" => "tax_provider_unavailable"}
          }
        )
      end

      context "without a tax integration" do
        let(:webhook_options) do
          {
            provider: nil,
            provider_code: nil,
            provider_error: {message: "The tax provider could not be reached after several attempts.", error_code: "tax_provider_unavailable"}
          }
        end

        it "sends an empty provider" do
          webhook_service.call

          expect(Webhook.order(created_at: :desc).first.payload).to eq(
            "webhook_type" => "customer.tax_provider_error",
            "object_type" => "tax_provider_customer_error",
            "organization_id" => organization.id,
            "tax_provider_customer_error" => {
              "lago_customer_id" => customer.id,
              "external_customer_id" => customer.external_id,
              "tax_provider" => nil,
              "tax_provider_code" => nil,
              "provider_error" => {"message" => "The tax provider could not be reached after several attempts.", "error_code" => "tax_provider_unavailable"}
            }
          )
        end
      end
    end
  end
end
