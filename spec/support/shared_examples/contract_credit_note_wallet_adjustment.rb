# frozen_string_literal: true

RSpec.shared_examples "a contract credit note with a wallet adjustment" do |path|
  context "when the wallet paid before tax", :premium do
    let(:customer) { create(:customer, organization:) }
    let(:invoice) do
      create(:invoice, organization:, customer:, invoice_type: :contract, status: :finalized, payment_status: :succeeded,
        fees_amount_cents: 100, prepaid_credit_before_tax_amount_cents: 50, sub_total_excluding_taxes_amount_cents: 50,
        sub_total_including_taxes_amount_cents: 50, total_amount_cents: 50, total_paid_amount_cents: 50)
    end
    let(:fee) do
      create(:product_fee, invoice:, subscription: nil, amount_cents: 100, precise_amount_cents: 100,
        precise_wallet_coverage_before_tax_amount_cents: 50)
    end
    let(:params) { {invoice_id: invoice.id, items: [{fee_id: fee.id, amount_cents: 25}]} }

    before { organization.enable_feature_flag!(:product_catalog) }

    it "returns the same rounded adjustment in the estimate, creation and retrieval" do
      # Each quarter of the fee leaves 12.5 cents to credit. The cumulative subtotal rounds to 13, then 25.
      [13, 12].each do |subtotal|
        amounts = {wallet_adjustment_amount_cents: 25 - subtotal, sub_total_excluding_taxes_amount_cents: subtotal}

        post_with_token(organization, "#{path}/estimate", credit_note: params)
        expect(response).to have_http_status(:success)
        expect(json[:estimated_credit_note]).to include(amounts)

        post_with_token(organization, path, credit_note: params.merge(reason: "other", credit_amount_cents: subtotal))
        expect(response).to have_http_status(:success)
        expect(json[:credit_note]).to include(amounts)

        get_with_token(organization, "#{path}/#{json[:credit_note][:lago_id]}")
        expect(response).to have_http_status(:success)
        expect(json[:credit_note]).to include(amounts)
      end
    end
  end
end
