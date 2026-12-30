# frozen_string_literal: true

require "rails_helper"

RSpec.describe Types::PaymentProviders::Stripe do
  subject { described_class }

  it do
    expect(subject).to have_field(:id).of_type("ID!")
    expect(subject).to have_field(:code).of_type("String!")
    expect(subject).to have_field(:name).of_type("String!")

    expect(subject).to have_field(:secret_key).of_type("ObfuscatedString").with_permission("organization:integrations:view")
    expect(subject).to have_field(:seller_profile).of_type("String").with_permission("organization:integrations:view")
    expect(subject).to have_field(:success_redirect_url).of_type("String").with_permission("organization:integrations:view")
    expect(subject).to have_field(:invoice_in_stripe).of_type("Boolean!")
    expect(subject).to have_field(:invoicing_integration_id).of_type("ID")
    expect(subject).to have_field(:supports_3ds).of_type("Boolean")
    expect(subject).to have_field(:require_terms_of_service_consent).of_type("Boolean")
  end
end
