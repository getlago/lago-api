# frozen_string_literal: true

RSpec.shared_examples "a v2 credit note list with wallet adjustments" do
  let(:credit_notes) do
    [10, 20, 30].map do |coverage|
      net = 100 - coverage
      invoice = create(:invoice, organization:, customer:, invoice_type: :contract, status: :finalized,
        fees_amount_cents: 100, prepaid_credit_before_tax_amount_cents: coverage,
        sub_total_excluding_taxes_amount_cents: net, sub_total_including_taxes_amount_cents: net, total_amount_cents: net)
      fee = create(:product_fee, invoice:, subscription: nil, amount_cents: 100, precise_amount_cents: 100,
        precise_wallet_coverage_before_tax_amount_cents: coverage)
      note = create(:credit_note, invoice:, customer:, total_amount_cents: net, credit_amount_cents: net,
        balance_amount_cents: net, taxes_amount_cents: 0)
      create(:credit_note_item, credit_note: note, fee:, amount_cents: 100, precise_amount_cents: 100)
      note
    end
  end

  it "loads fees once for the wallet adjustments on the page" do
    queries = []
    subscriber = ->(*, payload) { queries << payload[:sql] if payload[:sql].include?('FROM "fees"') }
    ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") { request }

    expect(response).to have_http_status(:ok)
    expect(json[:credit_notes].pluck(:wallet_adjustment_amount_cents)).to match_array([10, 20, 30])
    expect(queries.size).to eq(1)
  end
end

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
