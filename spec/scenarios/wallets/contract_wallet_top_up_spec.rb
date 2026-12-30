# frozen_string_literal: true

require "rails_helper"

describe "Contract wallet top-ups" do
  let(:organization) { create(:organization, :with_static_values, feature_flags: %w[product_catalog catalog_wallets], webhook_url: nil) }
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

  def top_up(params, **options)
    api_call(**options) { post_with_token(organization, "#{wallet_path}/transactions", {wallet_transaction: params}) }
  end

  def fetch_invoice(lago_id)
    api_call(perform_jobs: false, raise_on_error: false) { get_with_token(organization, "/api/v1/invoices/#{lago_id}") }[:invoice]
  end

  def wallet_balance_cents
    api_call { get_with_token(organization, wallet_path) }[:contract_wallet][:balance_cents]
  end

  def wallet_transactions
    api_call { get_with_token(organization, "#{wallet_path}/transactions") }[:wallet_transactions]
  end

  it "credits the wallet at once for a free top-up" do
    entry = top_up({credit_amount: "100.50", external_id: free_external_id})[:wallet_transaction]

    expect(entry).to include(status: "settled", direction: "inbound", reason: "top_up")
    expect(wallet_balance_cents).to eq(10_050) # 100.50 USD in cents
    expect(wallet_transactions.sole).to include(
      lago_id: entry[:lago_id], direction: "inbound", reason: "top_up", status: "settled",
      external_id: free_external_id, purchase_amount_cents: 0, credit_amount_cents: 10_050, credit_amount: "100.50",
      remaining_credit_amount_cents: 10_050, remaining_credit_amount: "100.50", lago_invoice_id: nil
    )
  end

  [true, false, nil].each do |setting|
    context "with a free top-up sent with an invoice_requires_successful_payment of #{setting.inspect}" do
      let(:free_params) { {credit_amount: "100.50", external_id: free_external_id, invoice_requires_successful_payment: setting} }

      it "ignores the value, on the request and on its retry with another value" do
        entry = top_up(free_params)[:wallet_transaction]
        replayed = top_up(free_params.merge(invoice_requires_successful_payment: !setting))[:wallet_transaction]

        expect(entry).to include(status: "settled", invoice_requires_successful_payment: nil)
        expect(replayed).to eq(entry)
        expect(wallet_balance_cents).to eq(10_050) # credited once
      end
    end
  end

  {"free" => 0, "paid" => 5_000}.each do |kind, purchase_amount_cents|
    it "refuses an invoice_requires_successful_payment that is not a boolean on a #{kind} top-up" do
      top_up(
        {credit_amount: "100.00", purchase_amount_cents:, external_id: paid_external_id, invoice_requires_successful_payment: "no"},
        raise_on_error: false
      )

      expect(response).to have_http_status(:unprocessable_content)
      expect(json[:details]).to eq([{code: "value_is_invalid", field: "invoice_requires_successful_payment", meta: {}}])
      expect(wallet_transactions).to be_empty
      expect(customer.invoices).to be_empty
    end
  end

  context "with a paid top-up whose invoice does not wait for the payment" do
    let(:paid_params) { {credit_amount: "100.00", purchase_amount_cents: 5_000, external_id: paid_external_id} }

    before { top_up({credit_amount: "100.50", external_id: free_external_id}) }

    [{}, {invoice_requires_successful_payment: nil}, {invoice_requires_successful_payment: false}].each do |setting|
      context "when it is sent with #{setting}" do
        it "finalizes the invoice and leaves the credits to the payment" do
          entry = top_up(paid_params.merge(setting))[:wallet_transaction]

          # The invoice is finalized by a job after the response, so the id shows once it is visible.
          expect(entry).to include(status: "pending", invoice_requires_successful_payment: false, lago_invoice_id: nil)
          listed = wallet_transactions.find { it[:lago_id] == entry[:lago_id] }
          expect(fetch_invoice(listed[:lago_invoice_id])).to include(
            invoice_type: "credit_purchase", status: "finalized", number: "ACM-8924-001-001", total_amount_cents: 5_000, payment_status: "pending"
          )
          expect(wallet_balance_cents).to eq(10_050) # the free top-up only

          expect(top_up(paid_params.merge(setting))[:wallet_transaction][:lago_id]).to eq(entry[:lago_id])
          top_up(paid_params.merge(invoice_requires_successful_payment: true), raise_on_error: false)
          expect(response).to have_http_status(:unprocessable_content)
          expect(json[:details]).to eq([{code: "value_already_exists", field: "external_id", meta: {}}])
          expect(customer.invoices.credit_purchase.count).to eq(1)
        end
      end
    end

    context "when another invoice holds the numbering lock" do
      let(:billing_entity) { build(:billing_entity, :with_static_values, organization: nil, document_numbering: "per_billing_entity") }
      let(:organization) do
        create(:organization, feature_flags: %w[product_catalog catalog_wallets], webhook_url: nil, billing_entities: [billing_entity])
      end

      it "answers the pending entry, then numbers the invoice once the lock is free" do
        entry = with_advisory_lock("billing_entity_sequential_id_#{billing_entity.id}", lock_released_after: 15.seconds) do
          # The clock is frozen, so nothing else ends a request that waits for the lock.
          Timeout.timeout(10) { top_up(paid_params, perform_jobs: false)[:wallet_transaction] }
        end

        expect(entry).to include(status: "pending", invoice_requires_successful_payment: false, lago_invoice_id: nil)

        perform_all_enqueued_jobs

        listed = wallet_transactions.find { it[:lago_id] == entry[:lago_id] }
        expect(fetch_invoice(listed[:lago_invoice_id])).to include(status: "finalized", number: "ACM-8924-202612-001")
        expect(wallet_balance_cents).to eq(10_050) # the free top-up only
      end
    end
  end

  context "with a paid top-up after a free one" do
    let(:paid_params) do
      {credit_amount: "100.00", purchase_amount_cents: 5_000, external_id: paid_external_id, invoice_requires_successful_payment: true}
    end
    let(:paid_entry) { top_up(paid_params)[:wallet_transaction] }

    before { top_up({credit_amount: "100.50", external_id: free_external_id}) }

    it "leaves the balance untouched until the credit purchase invoice is paid" do
      expect(paid_entry).to include(
        status: "pending", external_id: paid_external_id, purchase_amount_cents: 5_000, credit_amount_cents: 10_000, credit_amount: "100.00",
        invoice_requires_successful_payment: true
      )
      expect(wallet_balance_cents).to eq(10_050)

      listed = wallet_transactions.find { it[:lago_id] == paid_entry[:lago_id] }
      expect(listed).to include(
        direction: "inbound", reason: "top_up", status: "pending",
        external_id: paid_external_id, purchase_amount_cents: 5_000, credit_amount_cents: 10_000, credit_amount: "100.00",
        lago_invoice_id: nil
      )

      # The invoice stays open, an invisible status, so it is not readable through the API until it is paid.
      invoice = customer.invoices.credit_purchase.sole
      expect(fetch_invoice(invoice.id)).to be_nil
      expect(response).to have_http_status(:not_found)
      expect(invoice).to have_attributes(invoice_type: "credit_purchase", status: "open", customer:)
      expect(invoice).to have_attributes(currency: "USD", fees_amount_cents: 5_000, taxes_amount_cents: 0, total_amount_cents: 5_000)
      expect(invoice.fees.sole).to have_attributes(
        fee_type: "credit_purchase", amount_cents: 5_000, units: 100, unit_amount_cents: 50 # 100 credits at 0.50 USD each
      )
    end

    context "when a payment is recorded by hand", :premium do
      it "refuses it and leaves the purchase pending" do
        invoice = CatalogWalletTransaction.find(paid_entry[:lago_id]).invoice

        expect(create_payment(customer, invoice, 5_000, raise_on_error: false)).to include(code: "invoice_not_found")
        expect(response).to have_http_status(:not_found)
        expect(invoice.reload).to have_attributes(status: "open", payment_status: "pending")
        expect(invoice.payments).to be_empty
        expect(wallet_balance_cents).to eq(10_050)
        expect(wallet_transactions.find { it[:lago_id] == paid_entry[:lago_id] }).to include(status: "pending")
      end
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
