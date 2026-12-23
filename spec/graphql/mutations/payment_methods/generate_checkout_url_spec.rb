# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::PaymentMethods::GenerateCheckoutUrl do
  let(:required_permission) { "payment_methods:create" }
  let(:customer) { create(:customer, organization:) }
  let(:stripe_provider) { create(:stripe_provider, organization:) }
  let(:user) { membership.user }
  let(:payment_method) { create(:payment_method, customer:, organization:, is_default: true) }
  let(:mutation) do
    <<-GQL
      mutation($input: GenerateCheckoutUrlInput!) {
        generateCheckoutUrl(input: $input) {
          checkoutUrl
        }
      }
    GQL
  end

  let_it_be(:organization, refind: true) { create_default(:organization) }
  let_it_be(:membership) { create_default(:membership) }

  before do
    payment_method

    create(
      :stripe_customer,
      customer_id: customer.id,
      payment_provider: stripe_provider
    )

    customer.update!(payment_provider: "stripe", payment_provider_code: stripe_provider.code)

    allow(::Stripe::Checkout::Session).to receive(:create)
      .and_return({"url" => "https://example.com"})
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "payment_methods:create"

  context "with valid preconditions" do
    it "returns the checkout url" do
      result = execute_graphql(
        current_organization: organization,
        current_user: user,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {customerId: customer.id}
        }
      )

      data = result["data"]["generateCheckoutUrl"]

      expect(data["checkoutUrl"]).to eq("https://example.com")
    end
  end

  context "with multi_connection" do
    let(:other_stripe_provider) { create(:stripe_provider, organization:) }
    let(:connection) { create(:stripe_customer, customer:, payment_provider: other_stripe_provider, is_default: false) }

    before { organization.enable_feature_flag!(:multi_connection) }

    def execute(input)
      execute_graphql(
        current_organization: organization,
        current_user: user,
        permissions: required_permission,
        query: mutation,
        variables: {input: {customerId: customer.id}.merge(input)}
      )
    end

    it "generates the checkout url with the requested connection's provider" do
      result = execute(paymentProviderCustomerId: connection.id)

      expect(result["data"]["generateCheckoutUrl"]["checkoutUrl"]).to eq("https://example.com")
      expect(::Stripe::Checkout::Session).to have_received(:create)
        .with(anything, {api_key: other_stripe_provider.secret_key})
    end

    it "returns a validation error when no connection is requested" do
      result = execute({})

      expect_unprocessable_entity(result, details: {base: ["no_linked_payment_provider"]})
      expect(::Stripe::Checkout::Session).not_to have_received(:create)
    end

    it "returns a validation error for a connection of another customer" do
      other_connection = create(:stripe_customer, customer: create(:customer, organization:), payment_provider: stripe_provider)

      result = execute(paymentProviderCustomerId: other_connection.id)

      expect_unprocessable_entity(result, details: {base: ["no_linked_payment_provider"]})
      expect(::Stripe::Checkout::Session).not_to have_received(:create)
    end
  end

  context "when customer is not found" do
    it "returns an error" do
      result = execute_graphql(
        current_organization: organization,
        current_user: user,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            customerId: "foo_bar"
          }
        }
      )

      expect_not_found(result)
    end
  end
end
