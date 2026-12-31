# frozen_string_literal: true

# Expects a `subject` that posts `params`, for a Stripe customer.
RSpec.shared_examples "refuses an invalid success_redirect_url" do
  def expect_refusal(code, meta: {})
    subject

    expect(response).to have_http_status(:unprocessable_content)
    expect(json).to eq(code: "validation_errors", details: [{code:, field: "success_redirect_url", meta:}])
    expect(::Stripe::Checkout::Session).not_to have_received(:create)
  end

  {
    "a number" => 1,
    "a list" => ["https://app.eu.getlago.com"],
    "an object" => {url: "https://app.eu.getlago.com"},
    "blank" => "",
    "without a scheme" => "app.eu.getlago.com/billing",
    "without a host" => "https:///billing",
    "not http" => "javascript://app.eu.getlago.com/%0Aalert(1)",
    "malformed" => "https://app.eu.getlago.com\\@example.com"
  }.each do |description, value|
    context "when success_redirect_url is #{description}" do
      let(:params) { {success_redirect_url: value} }

      it("returns url_is_invalid") { expect_refusal("url_is_invalid") }
    end
  end

  context "when success_redirect_url is over 1,024 characters" do
    let(:params) { {success_redirect_url: "https://app.eu.getlago.com/".ljust(1025, "a")} }

    it("returns value_is_too_long") { expect_refusal("value_is_too_long", meta: {max_length: 1024}) }
  end

  [
    "https://example.com/billing",
    "http://app.eu.getlago.com",
    "https://app.eu.getlago.com:8443",
    "https://app.eu.getlago.com.example.com",
    "https://app.eu.getlago.com@example.com"
  ].each do |url|
    context "when success_redirect_url is #{url}" do
      let(:params) { {success_redirect_url: url} }

      it("returns url_not_allowed") { expect_refusal("url_not_allowed") }
    end
  end

  context "when the deployment allows no origin" do
    let(:allowed_origins) { [] }

    it("returns url_not_allowed") { expect_refusal("url_not_allowed") }
  end
end
