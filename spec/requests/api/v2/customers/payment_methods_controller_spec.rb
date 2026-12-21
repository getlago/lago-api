# frozen_string_literal: true

require "rails_helper"

RSpec.describe Api::V2::Customers::PaymentMethodsController do
  let_it_be(:organization, refind: true) { create(:organization, feature_flags: ["product_catalog"]) }
  let(:customer) { create(:customer, organization:) }
  let(:payment_provider) { create(:stripe_provider, organization:) }
  let(:payment_provider_customer) { create(:stripe_customer, customer:, payment_provider:) }
  let(:payment_method) do
    create(
      :payment_method,
      payment_provider_customer:,
      is_default: false,
      details: {type: "card", brand: "visa", last4: "4242", expiration_month: 2, expiration_year: 2030}
    )
  end
  let(:other_customer) { create(:customer, organization:) }
  let(:other_payment_provider_customer) { create(:stripe_customer, customer: other_customer, payment_provider:) }
  let(:other_payment_method) { create(:payment_method, payment_provider_customer: other_payment_provider_customer) }
  let(:customer_path) { "/api/v2/customers/#{customer.external_id}" }
  let(:expected_payload) do
    {
      lago_id: payment_method.id,
      lago_customer_id: customer.id,
      external_customer_id: customer.external_id,
      is_default: false,
      payment_provider_code: payment_method.payment_provider.code,
      payment_provider_name: payment_method.payment_provider.name,
      payment_provider_type: "stripe",
      provider_method_id: "ext_123",
      details: {
        type: "card",
        brand: "visa",
        last4: "4242",
        expiration_month: "02", # stored 2
        expiration_year: "2030" # stored 2030
      },
      created_at: payment_method.created_at.iso8601(6),
      updated_at: payment_method.updated_at.iso8601(6),
      deleted_at: nil
    }
  end

  def create_dated_payment_method(created_at)
    create(:payment_method, payment_provider_customer:, is_default: false, provider_method_id: SecureRandom.uuid, created_at:)
  end

  describe "GET /api/v2/customers/:external_id/payment_methods" do
    subject { get_with_token(organization, "#{customer_path}/payment_methods", params) }

    let(:params) { {} }

    before do
      payment_method
      other_payment_method
    end

    include_examples "requires API permission", "payment_method", "read"

    it "lists the payment methods of the customer only, with the v2 payload" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:payment_methods].sole).to eq(expected_payload)
      expect(json[:meta]).to eq(next_cursor: nil, prev_cursor: nil)
    end

    it_behaves_like "a cursor paginated v2 endpoint", collection: :payment_methods, model: PaymentMethod do
      let(:paginated_path) { "#{customer_path}/payment_methods" }
      let(:create_paginated_record) { method(:create_dated_payment_method) }
    end

    it_behaves_like "a v2 list filtered on created_at", collection: :payment_methods do
      let(:filtered_path) { "#{customer_path}/payment_methods" }
      let(:create_filtered_record) { method(:create_dated_payment_method) }
    end

    context "with offset pagination parameters" do
      let(:params) { {page: 2} }

      it "refuses them, as the list pages with cursors" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json[:code]).to eq("invalid_pagination_parameter")
      end
    end

    context "with expands" do
      let(:params) { {expands: %w[customer]} }

      it "refuses them, as a list never expands" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json[:code]).to eq("expand_not_supported")
      end
    end

    context "with an unknown customer" do
      let(:customer_path) { "/api/v2/customers/unknown" }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("customer")
      end
    end

    context "when the organization is not on the product catalog", product_catalog: false do
      let(:organization) { create(:organization) }

      it "returns a forbidden error" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json[:code]).to eq("feature_unavailable")
      end
    end
  end

  describe "PUT /api/v2/customers/:external_id/payment_methods/:id/set_as_default" do
    subject { put_with_token(organization, "#{customer_path}/payment_methods/#{payment_method_id}/set_as_default") }

    let(:payment_method_id) { payment_method.id }

    include_examples "requires API permission", "payment_method", "write"

    it "makes it the default payment method and returns it" do
      subject

      expect(response).to have_http_status(:success)
      payment_method.reload
      expect(json[:payment_method]).to eq(expected_payload.merge(is_default: true))
    end

    context "with a payment method of another customer" do
      let(:payment_method_id) { other_payment_method.id }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("payment_method")
      end
    end
  end

  describe "DELETE /api/v2/customers/:external_id/payment_methods/:id" do
    subject { delete_with_token(organization, "#{customer_path}/payment_methods/#{payment_method_id}") }

    let(:payment_method_id) { payment_method.id }

    include_examples "requires API permission", "payment_method", "write"

    it "discards the payment method and returns it with its deletion time" do
      subject

      expect(response).to have_http_status(:success)
      expect(payment_method.reload).to be_discarded
      expect(json[:payment_method]).to eq(expected_payload.merge(deleted_at: payment_method.deleted_at.iso8601(6)))
    end

    context "with a payment method of another customer" do
      let(:payment_method_id) { other_payment_method.id }

      it "returns a not found error and keeps it" do
        subject

        expect(response).to be_v2_not_found_error("payment_method")
        expect(other_payment_method.reload).not_to be_discarded
      end
    end
  end
end
