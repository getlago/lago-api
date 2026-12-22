# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Whop::Payments::CreateCheckoutLinkService do
  subject(:result) { described_class.call(payment_provider: whop_provider, payable: invoice, amount_cents: 1_500, title: "Invoice ACME-001") }

  let(:whop_provider) { create(:whop_provider, success_redirect_url: nil) }
  let(:invoice) { create(:invoice, organization: whop_provider.organization, currency: "JPY") }

  before do
    stub_request(:post, "https://api.whop.com/api/v1/checkout_configurations")
      .to_return(status: 200, body: File.read("spec/fixtures/whop/checkout_configuration.json"))
  end

  it "creates a payment-mode checkout for the amount and returns its link and id" do
    expect(result.payment_url).to eq("https://whop.com/checkout/ch_Lago1234567890")
    expect(result.checkout_configuration_id).to eq("ch_Lago1234567890")

    expect(WebMock).to have_requested(:post, "https://api.whop.com/api/v1/checkout_configurations").with(body: hash_including(
      "mode" => "payment",
      "redirect_url" => PaymentProviders::WhopProvider::SUCCESS_REDIRECT_URL,
      "variant" => {"currency" => "jpy", "billing_type" => "one_time", "initial_price" => 1500.0, "override_tax_type" => "inclusive", "adaptive_pricing_enabled" => false, "title" => "Invoice ACME-001"}
    ))
  end
end
