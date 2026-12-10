# frozen_string_literal: true

require "rails_helper"

RSpec.describe Types::ActivityLogs::ResourceTypeEnum do
  it "enumerates the correct values" do
    expect(described_class.values.keys).to match_array(
      %w[
        billable_metric
        plan
        catalog_plan
        customer
        invoice
        credit_note
        billing_entity
        subscription
        wallet
        coupon
        payment_request
        feature
        payment_receipt
        product_category
        product
        product_filter
        rate_card
        rate_card_rate
        plan_rate_card
        contract_rate_card
        contract
        quote
        order_form
        order
        plan_wallet
        contract_wallet
        contract_wallet_credit_allocation
        plan_wallet_credit_allocation
      ]
    )
  end
end
