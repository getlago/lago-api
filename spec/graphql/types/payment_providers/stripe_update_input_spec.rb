# frozen_string_literal: true

require "rails_helper"

RSpec.describe Types::PaymentProviders::StripeUpdateInput do
  subject { described_class }

  it do
    expect(subject).to accept_argument(:invoice_in_stripe).of_type("Boolean")
  end
end
