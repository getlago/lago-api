# frozen_string_literal: true

require "rails_helper"

# The contract wallet pays for September at finalization, at the configured tax stage.
describe "A contract invoice paid by its contract wallet", :premium do
  include_context "with webhook tracking"

  let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let(:customer) { organization.customers.find_by!(external_id: "wallet-customer") }
  let(:wallet_path) { "/api/v2/contracts/wallet-contract/wallets/ai_credits" }
  let(:before_tax_wallet_path) { "/api/v2/contracts/wallet-contract/wallets/service_credits" }
  let(:started_at) { Time.zone.parse("2026-09-01 00:00:00") }
  let(:tax_application) { "tax_on_consumption" }
  let(:top_up_credit) { "60" }
  let(:before_tax_top_up_credit) { nil }
  let(:voided_credit) { nil }
  let(:grace_period) { 0 }
  let(:billing_timing) { "arrears" }
  let(:rate_change_at) { nil }
  let(:terminated_at) { nil }
  let(:pricing_unit) { nil }
  let(:tax) { nil }

  around do |example|
    travel_to(started_at - 1.day)
    example.run
  ensure
    travel_back
  end

  before do
    stub_pdf_generation
    create_or_update_customer({
      external_id: "wallet-customer", timezone: "UTC", currency: "USD", billing_configuration: {invoice_grace_period: grace_period}
    })

    api_call do
      post_with_token(organization, "/api/v2/products", {product: {name: "Platform", code: "platform", product_type: "fixed"}})
    end
    api_call do
      post_with_token(organization, "/api/v2/rate_cards", {rate_card: {
        name: "Platform", code: "platform-card", product_code: "platform", currency: "USD", billing_timing:,
        applied_pricing_unit_code: pricing_unit&.code, tax_codes: tax && [tax.code],
        rates: [{
          code: "platform-rate", effective_from: started_at.iso8601, rate_model: "standard",
          applied_pricing_unit_conversion_rate: pricing_unit && "0.50",
          billing_interval_unit: "month", rate_properties: {amount: "100"}
        }.compact]
      }.compact})
    end
    if rate_change_at
      api_call do
        post_with_token(organization, "/api/v2/rate_cards/platform-card/rates", {rate: {
          code: "platform-rate-2", effective_from: rate_change_at.iso8601, rate_model: "standard",
          billing_interval_unit: "month", rate_properties: {amount: "200"}
        }})
      end
    end
    api_call { post_with_token(organization, "/api/v2/plans", {plan: {name: "Wallet plan", code: "wallet-plan", currency: "USD"}}) }
    api_call do
      post_with_token(organization, "/api/v2/plans/wallet-plan/applied_rate_cards", {applied_rate_card: {rate_card_code: "platform-card", units: 1}})
    end
    create_plan_wallet(code: "ai_credits", name: "AI credits", priority: 10, tax_application:)
    if before_tax_top_up_credit
      create_plan_wallet(code: "service_credits", name: "Service credits", priority: 20, tax_application: "tax_on_purchase")
    end

    travel_to(started_at + 5.minutes) do
      api_call do
        post_with_token(organization, "/api/v2/contracts", {contract: {
          external_id: "wallet-contract", code: "default", external_customer_id: "wallet-customer", plan_code: "wallet-plan",
          started_at: started_at.iso8601
        }})
      end
    end

    top_up = travel_to(started_at + 4.days) do
      if before_tax_top_up_credit
        top_up_wallet(before_tax_wallet_path, credit_amount: before_tax_top_up_credit, external_id: "before-tax-top-up")
      end
      top_up_wallet(wallet_path, credit_amount: top_up_credit, external_id: "free-top-up-0123456789")
    end

    if voided_credit
      travel_to(started_at + 10.days) do
        api_call do
          post_with_token(organization, "#{wallet_path}/transactions/#{top_up[:lago_id]}/void", {wallet_transaction: {
            credit_amount: voided_credit, external_id: "void-before-invoice"
          }})
        end
      end
    end

    if terminated_at
      travel_to(terminated_at) { api_call { delete_with_token(organization, "/api/v2/contracts/wallet-contract") } }
    end

    travel_to(Time.zone.parse("2026-10-01 00:05:00")) do
      clock_job { Clock::ScheduleBillingOperationsJob.perform_later }
    end
  end

  def create_plan_wallet(code:, name:, priority:, tax_application:)
    api_call do
      post_with_token(organization, "/api/v2/plans/wallet-plan/wallets", {plan_wallet: {
        code:, name:, currency: "USD", priority:, tax_application:
      }})
    end
  end

  def top_up_wallet(path, credit_amount:, external_id:)
    api_call do
      post_with_token(organization, "#{path}/transactions", {wallet_transaction: {credit_amount:, external_id:}})
    end[:wallet_transaction]
  end

  def wallet
    api_call { get_with_token(organization, wallet_path) }[:contract_wallet]
  end

  def wallet_transactions(reason)
    api_call { get_with_token(organization, "#{wallet_path}/transactions", {reason:}) }[:wallet_transactions]
  end

  def wallet_consumptions(path = wallet_path)
    api_call { get_with_token(organization, "#{path}/consumptions") }[:wallet_consumptions]
  end

  def invoice_wallet_credits(invoice)
    api_call do
      get_with_token(organization, "/api/v2/invoices/#{invoice.id}", {expands: %w[applied_wallet_credits]})
    end[:invoice].fetch(:applied_wallet_credits)
  end

  it "pays the finalized invoice from the wallet and leaves the rest to pay" do
    invoice = customer.invoices.sole

    expect(invoice).to have_attributes(
      status: "finalized", fees_amount_cents: 10_000, prepaid_credit_after_tax_amount_cents: 6_000,
      total_amount_cents: 10_000 - 6_000, payment_status: "pending" # September's 100 USD, no tax, minus the 60 USD top-up
    )
    expect(invoice.fees.sole.precise_wallet_coverage_after_tax_amount_cents).to eq(6_000)
    expect(wallet[:balance_cents]).to eq(0)
  end

  it "links the debit to the same invoice in the webhook and the API" do
    debit = wallet_transactions("invoice_application").sole
    event = webhooks_sent.select do |webhook|
      webhook[:webhook_type] == "contract_wallet_transaction.created" &&
        webhook.dig(:contract_wallet_transaction, :reason) == "invoice_application"
    end.sole

    expect(debit[:lago_invoice_id]).to eq(customer.invoices.sole.id)
    expect(event[:contract_wallet_transaction]).to include(debit.slice(:lago_id, :lago_invoice_id))
  end

  context "with before-tax and after-tax wallets" do
    let(:before_tax_top_up_credit) { "30" }
    let(:tax) { create(:tax, organization:, rate: 20) }

    it "reports the tax and each wallet's share on the finalized invoice and its fee" do
      invoice_id = customer.invoices.sole.id
      invoice = api_call do
        get_with_token(organization, "/api/v2/invoices/#{invoice_id}", {expands: %w[fees applied_wallet_credits]})
      end.fetch(:invoice)

      taxable_amount_cents = 10_000 - 3_000 # $100 fee less $30 before-tax credit
      taxes_amount_cents = taxable_amount_cents * 20 / 100
      taxed_amount_cents = taxable_amount_cents + taxes_amount_cents
      amounts = {
        wallet_credits_before_tax_amount_cents: 3_000, sub_total_excluding_taxes_amount_cents: taxable_amount_cents,
        taxes_amount_cents:, sub_total_including_taxes_amount_cents: taxed_amount_cents,
        wallet_credits_after_tax_amount_cents: 6_000, total_amount_cents: taxed_amount_cents - 6_000
      }
      expect(invoice).to include(status: "finalized", fees_amount_cents: 10_000, **amounts)
      expect(invoice.fetch(:fees).sole).to include(amount_cents: 10_000, **amounts)

      before_tax_consumption = wallet_consumptions(before_tax_wallet_path).sole
      after_tax_consumption = wallet_consumptions.sole
      expect(before_tax_consumption).to include(
        lago_invoice_id: invoice_id, credit_amount_cents: invoice.fetch(:wallet_credits_before_tax_amount_cents)
      )
      expect(after_tax_consumption).to include(
        lago_invoice_id: invoice_id, credit_amount_cents: invoice.fetch(:wallet_credits_after_tax_amount_cents)
      )
      expect(invoice.fetch(:applied_wallet_credits)).to contain_exactly(
        {
          lago_wallet_id: before_tax_consumption.fetch(:lago_wallet_id), wallet_code: "service_credits", tax_application: "tax_on_purchase",
          free_credit_amount: "30.00", purchased_credit_amount: "0.00", total_credit_amount: "30.00"
        },
        {
          lago_wallet_id: after_tax_consumption.fetch(:lago_wallet_id), wallet_code: "ai_credits", tax_application: "tax_on_consumption",
          free_credit_amount: "60.00", purchased_credit_amount: "0.00", total_credit_amount: "60.00"
        }
      )
    end
  end

  context "when the wallet holds more than the invoice" do
    let(:top_up_credit) { "150" }

    it "pays the whole invoice and keeps the rest" do
      expect(customer.invoices.sole).to have_attributes(
        status: "finalized", prepaid_credit_after_tax_amount_cents: 10_000, total_amount_cents: 0, payment_status: "succeeded"
      )
      expect(wallet[:balance_cents]).to eq(15_000 - 10_000)
    end
  end

  context "when a fee is priced in a pricing unit" do
    let(:pricing_unit) { create(:pricing_unit, organization:, code: "tokens", short_name: "tok") }
    let(:top_up_credit) { "30" }

    it "reports the partially covered currency credits, not the fee's pricing units" do
      invoice = customer.invoices.sole
      expect(invoice.fees.sole.pricing_unit_usage).to have_attributes(pricing_unit:, amount_cents: 10_000)
      expect(invoice).to have_attributes(
        fees_amount_cents: 5_000, prepaid_credit_after_tax_amount_cents: 3_000, total_amount_cents: 2_000
      ) # 100 tokens at $0.50 each, less $30 of wallet credit
      expect(invoice_wallet_credits(invoice).sole).to include(
        tax_application: "tax_on_consumption", free_credit_amount: "30.00", purchased_credit_amount: "0.00",
        total_credit_amount: wallet_consumptions.sole.fetch(:credit_amount)
      )
    end
  end

  context "with a grace period" do
    let(:grace_period) { 2 }

    context "when the credit was taxed on purchase" do
      let(:tax_application) { "tax_on_purchase" }

      it "waits for finalization and debits against the refreshed fee" do
        invoice = customer.invoices.sole
        expect(invoice).to have_attributes(status: "draft", prepaid_credit_before_tax_amount_cents: 0)
        expect(wallet_transactions("invoice_application")).to be_empty
        expect(invoice_wallet_credits(invoice)).to eq([])

        travel_to(Time.zone.parse("2026-10-03 01:00:00")) { clock_job { Clock::FinalizeInvoicesJob.perform_later } }

        expect(invoice.reload).to have_attributes(status: "finalized", prepaid_credit_before_tax_amount_cents: 6_000,
          prepaid_credit_amount_cents: 0, total_amount_cents: 4_000)
        expect(invoice.fees.sole.precise_wallet_coverage_before_tax_amount_cents).to eq(6_000)
        expect(wallet_transactions("invoice_application").size).to eq(1)
        expect(invoice_wallet_credits(invoice).sole).to include(
          tax_application: "tax_on_purchase", free_credit_amount: "60.00", purchased_credit_amount: "0.00",
          total_credit_amount: wallet_consumptions.sole.fetch(:credit_amount)
        )
      end

      context "when a manual offset would exceed the balance after wallet payment" do
        let(:top_up_credit) { "80" }
        let(:invoice) { customer.invoices.sole }

        it "rejects the offset during the grace period and finalizes with only the wallet payment" do
          post_with_token(organization, "/api/v1/credit_notes", {credit_note: {
            invoice_id: invoice.id, reason: "other", offset_amount_cents: 5_000,
            items: [{fee_id: invoice.fees.sole.id, amount_cents: 5_000}]
          }})

          expect(response).to have_http_status(:method_not_allowed)
          expect(json[:code]).to eq("invalid_type_or_status")
          expect(invoice.credit_notes).to be_empty
          expect(invoice.invoice_settlements).to be_empty
          expect(wallet[:balance_cents]).to eq(8_000)

          travel_to(Time.zone.parse("2026-10-03 01:00:00")) { clock_job { Clock::FinalizeInvoicesJob.perform_later } }

          expect(invoice.reload).to have_attributes(status: "finalized", prepaid_credit_before_tax_amount_cents: 8_000,
            total_amount_cents: 10_000 - 8_000, total_due_amount_cents: 10_000 - 8_000)
        end
      end
    end

    it "pays nothing on the draft and pays when the grace period ends" do
      expect(customer.invoices.sole).to have_attributes(status: "draft", prepaid_credit_after_tax_amount_cents: 0, total_amount_cents: 10_000)
      expect(wallet[:balance_cents]).to eq(6_000)

      travel_to(Time.zone.parse("2026-10-03 01:00:00")) { clock_job { Clock::FinalizeInvoicesJob.perform_later } }

      expect(customer.invoices.sole).to have_attributes(
        status: "finalized", prepaid_credit_after_tax_amount_cents: 6_000, total_amount_cents: 10_000 - 6_000
      )
      expect(wallet[:balance_cents]).to eq(0)
    end
  end

  context "when the contract ends inside an advance window that a rate change splits" do
    let(:billing_timing) { "advance" }
    let(:rate_change_at) { Time.zone.parse("2026-09-16 00:00:00") }
    let(:grace_period) { 10 }
    let(:terminated_at) { Time.zone.parse("2026-09-08 00:00:00") }
    let(:top_up_credit) { "500" }

    it "pays every fee of the draft once it is finalized, the one starting after the termination included" do
      invoice = customer.invoices.sole
      expect(invoice.fees.map { [it.properties["from_datetime"], it.amount_cents] }).to match_array([
        ["2026-09-01T00:00:00.000000Z", 10_000], ["2026-09-16T00:00:00.000000Z", 20_000] # one window, split by the Sep 16 rate
      ])
      expect(invoice).to have_attributes(status: "draft", prepaid_credit_after_tax_amount_cents: 0)

      travel_to(Time.zone.parse("2026-10-01 01:00:00")) { clock_job { Clock::FinalizeInvoicesJob.perform_later } }

      expect(invoice.reload).to have_attributes(
        status: "finalized", prepaid_credit_after_tax_amount_cents: 10_000 + 20_000, total_amount_cents: 0
      )
      expect(wallet[:balance_cents]).to eq(50_000 - 30_000)

      payload = api_call { get_with_token(organization, "/api/v2/invoices/#{invoice.id}", {expands: %w[fees applied_wallet_credits]}) }[:invoice]
      expect(payload[:wallet_credits_after_tax_amount_cents]).to eq(10_000 + 20_000)
      expect(payload[:fees].pluck(:wallet_credits_after_tax_amount_cents, :total_amount_cents))
        .to match_array([[10_000, 0], [20_000, 0]])
      expect(payload[:fees].flat_map(&:keys)).not_to include(:total_after_credits_amount_cents)
      expect(payload[:applied_wallet_credits].sole).to include(
        tax_application: "tax_on_consumption", free_credit_amount: "300.00", purchased_credit_amount: "0.00", total_credit_amount: "300.00"
      )
    end

    context "when a wallet alert write holds the contract", transaction: false do
      it "finalizes the draft while the write holds the contract" do
        invoice = customer.invoices.sole
        contract = Contract.find_by!(organization:, external_id: "wallet-contract")
        wallet = CatalogWallet.find_by!(organization:, contract:)
        alert_connection = ApplicationRecord.connection_pool.checkout
        finalizer = nil

        travel_to(Time.zone.parse("2026-10-01 01:00:00")) do
          # The lock order of UsageMonitoring::CatalogWalletAlerts::BaseService#lock_wallet: the contract, then the wallet
          alert_connection.transaction do
            alert_connection.execute("SELECT 1 FROM contracts WHERE id = #{alert_connection.quote(contract.id)} FOR SHARE")
            finalizer = Thread.new do
              ApplicationRecord.connection_pool.with_connection { Invoices::FinalizeJob.perform_now(Invoice.find(invoice.id)) }
            end
            # The payment commits while the alert holds the contract, and only the refresh flag after it waits.
            Timeout.timeout(10) { sleep(0.05) until wallet.reload.balance_cents == 50_000 - 30_000 }
            expect(invoice.reload).to be_finalized
            alert_connection.execute("SELECT 1 FROM catalog_wallets WHERE id = #{alert_connection.quote(wallet.id)} FOR NO KEY UPDATE")
          end
          Timeout.timeout(10) { finalizer.value }
        ensure
          ApplicationRecord.connection_pool.checkin(alert_connection)
          finalizer&.join(10)
        end

        expect(invoice.reload).to have_attributes(status: "finalized", prepaid_credit_after_tax_amount_cents: 10_000 + 20_000)
      end
    end
  end

  context "when part of the top-up is voided before the invoice" do
    let(:voided_credit) { "25" }

    it "pays the invoice from what the void left and leaves the void as it was" do
      invoice = customer.invoices.sole
      top_up = wallet_transactions("top_up").sole
      void = wallet_transactions("void").sole
      payment = wallet_transactions("invoice_application").sole

      expect(invoice).to have_attributes(
        prepaid_credit_after_tax_amount_cents: 6_000 - 2_500, # the 60 USD top-up less the 25 USD void
        total_amount_cents: 10_000 - 3_500, payment_status: "pending"
      )
      expect(payment).to include(lago_invoice_id: invoice.id, credit_amount_cents: 3_500)
      expect(wallet_consumptions).to contain_exactly(
        hash_including(
          lago_inbound_wallet_transaction_id: top_up[:lago_id], lago_outbound_wallet_transaction_id: void[:lago_id],
          lago_fee_id: nil, lago_invoice_id: nil, credit_amount_cents: 2_500,
          created_at: "2026-09-11T00:00:00.000000Z", updated_at: "2026-09-11T00:00:00.000000Z" # the void, untouched at billing
        ),
        hash_including(
          lago_inbound_wallet_transaction_id: top_up[:lago_id], lago_outbound_wallet_transaction_id: payment[:lago_id],
          lago_fee_id: invoice.fees.sole.id, lago_invoice_id: invoice.id, credit_amount_cents: 3_500
        )
      )
      expect(top_up[:remaining_credit_amount_cents]).to eq(6_000 - 2_500 - 3_500)
      expect(wallet[:balance_cents]).to eq(6_000 - 2_500 - 3_500)
    end
  end
end
