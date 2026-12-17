# frozen_string_literal: true

require "rails_helper"

describe "Contract wallet top-ups" do
  let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets], webhook_url: nil) }
  let(:customer) { organization.customers.find_by!(external_id: "top-up-customer") }
  let(:wallet_path) { "/api/v2/contracts/top-up-contract/wallets/ai_credits" }
  let(:free_external_id) { "free-top-up-0123456789" }
  let(:paid_external_id) { "paid-top-up-0123456789" }

  around do |example|
    travel_to(Time.zone.parse("2026-12-01 12:00:00"))
    example.run
  ensure
    travel_back
  end

  before do
    create_or_update_customer({external_id: "top-up-customer", email: "top-up@example.com", timezone: "UTC", currency: "USD"})
    create_plan_with_wallet("top-up-plan")
    create_contract("top-up-contract", "top-up-plan")
  end

  def create_plan_with_wallet(plan_code)
    api_call do
      post_with_token(organization, "/api/v2/plans", {plan: {name: plan_code, code: plan_code, currency: "USD"}})
    end
    api_call do
      post_with_token(organization, "/api/v2/plans/#{plan_code}/wallets", {plan_wallet: {
        code: "ai_credits", name: "AI credits", currency: "USD", priority: 10
      }})
    end
  end

  def create_contract(external_id, plan_code)
    api_call do
      post_with_token(organization, "/api/v2/contracts", {contract: {
        external_id:, code: "default", external_customer_id: "top-up-customer", plan_code:, started_at: Time.current.iso8601
      }})
    end
  end

  def top_up(params)
    api_call { post_with_token(organization, "#{wallet_path}/transactions", {wallet_transaction: params}) }
  end

  def wallet_balance_cents
    api_call { get_with_token(organization, wallet_path) }[:contract_wallet][:balance_cents]
  end

  def wallet_transactions
    api_call { get_with_token(organization, "#{wallet_path}/transactions") }[:wallet_transactions]
  end

  it "credits the wallet at once for a free top-up" do
    entry = top_up(credit_amount: "100.50", external_id: free_external_id)[:wallet_transaction]

    expect(entry).to include(status: "settled", direction: "inbound", reason: "top_up")
    expect(wallet_balance_cents).to eq(10_050) # 100.50 USD in cents
    expect(wallet_transactions.sole).to include(
      lago_id: entry[:lago_id], direction: "inbound", reason: "top_up", status: "settled",
      external_id: free_external_id, purchase_amount_cents: 0, credit_amount_cents: 10_050, credit_amount: "100.50",
      remaining_credit_amount_cents: 10_050, remaining_credit_amount: "100.50", lago_invoice_id: nil
    )
  end

  context "with a paid top-up after a free one" do
    let(:paid_params) { {credit_amount: "100.00", purchase_amount_cents: 5_000, external_id: paid_external_id} }
    let(:paid_entry) { top_up(paid_params)[:wallet_transaction] }

    before { top_up(credit_amount: "100.50", external_id: free_external_id) }

    it "leaves the balance untouched until the credit purchase invoice is paid" do
      expect(paid_entry).to include(
        status: "pending", external_id: paid_external_id, purchase_amount_cents: 5_000, credit_amount_cents: 10_000, credit_amount: "100.00"
      )
      expect(wallet_balance_cents).to eq(10_050)

      listed = wallet_transactions.find { it[:lago_id] == paid_entry[:lago_id] }
      expect(listed).to include(
        direction: "inbound", reason: "top_up", status: "pending",
        external_id: paid_external_id, purchase_amount_cents: 5_000, credit_amount_cents: 10_000, credit_amount: "100.00",
        lago_invoice_id: be_present
      )

      # The invoice stays open, an invisible status, so it is not readable through the API until payment is wired.
      invoice = Invoice.find(listed[:lago_invoice_id])
      expect(invoice).to have_attributes(invoice_type: "credit_purchase", status: "open", customer:)
      expect(invoice).to have_attributes(currency: "USD", fees_amount_cents: 5_000, taxes_amount_cents: 0, total_amount_cents: 5_000)
      expect(invoice.fees.sole).to have_attributes(
        fee_type: "credit_purchase", amount_cents: 5_000, units: 100, unit_amount_cents: 50 # 100 credits at 0.50 USD each
      )
    end

    context "when the same paid request is sent again" do
      it "answers the first entry without a second invoice" do
        first_id = paid_entry[:lago_id]

        replayed = top_up(paid_params)[:wallet_transaction]

        expect(replayed[:lago_id]).to eq(first_id)
        expect(wallet_transactions.count { it[:status] == "pending" }).to eq(1)
        expect(customer.invoices.credit_purchase.count).to eq(1)
        expect(Fee.where(invoice: customer.invoices.credit_purchase).count).to eq(1)
      end
    end
  end
end
