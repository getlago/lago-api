# frozen_string_literal: true

require "rails_helper"

# A contract's card bills September; the contract wallet pays the invoice after tax at finalization.
describe "A contract invoice paid by its contract wallet", :premium do
  let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets], webhook_url: nil) }
  let(:customer) { organization.customers.find_by!(external_id: "wallet-customer") }
  let(:wallet_path) { "/api/v2/contracts/wallet-contract/wallets/ai_credits" }
  let(:started_at) { Time.zone.parse("2026-09-01 00:00:00") }
  let(:tax_application) { "tax_on_consumption" }
  let(:top_up_credit) { "60" }
  let(:voided_credit) { nil }
  let(:grace_period) { 0 }
  let(:plan_tax) { nil }
  let(:billing_timing) { "arrears" }
  let(:rate_change_at) { nil }
  let(:terminated_at) { nil }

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
        rates: [{
          code: "platform-rate", effective_from: started_at.iso8601, rate_model: "standard",
          billing_interval_unit: "month", rate_properties: {amount: "100"}
        }]
      }})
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
    api_call do
      post_with_token(organization, "/api/v2/plans/wallet-plan/wallets", {plan_wallet: {
        code: "ai_credits", name: "AI credits", currency: "USD", priority: 10, tax_application:
      }})
    end

    if plan_tax
      catalog_plan = CatalogPlan.find_by!(organization:, code: "wallet-plan")
      create(:plan_applied_tax, organization:, plan: nil, catalog_plan:, tax: plan_tax)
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
      api_call do
        post_with_token(organization, "#{wallet_path}/transactions", {wallet_transaction: {
          credit_amount: top_up_credit, external_id: "free-top-up-0123456789"
        }})
      end[:wallet_transaction]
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

  def wallet
    api_call { get_with_token(organization, wallet_path) }[:contract_wallet]
  end

  def wallet_transactions(reason)
    api_call { get_with_token(organization, "#{wallet_path}/transactions", {reason:}) }[:wallet_transactions]
  end

  def wallet_consumptions
    api_call { get_with_token(organization, "#{wallet_path}/consumptions") }[:wallet_consumptions]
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

  context "when the wallet holds more than the invoice" do
    let(:top_up_credit) { "150" }

    it "pays the whole invoice and keeps the rest" do
      expect(customer.invoices.sole).to have_attributes(
        status: "finalized", prepaid_credit_after_tax_amount_cents: 10_000, total_amount_cents: 0, payment_status: "succeeded"
      )
      expect(wallet[:balance_cents]).to eq(15_000 - 10_000)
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

        travel_to(Time.zone.parse("2026-10-03 01:00:00")) { clock_job { Clock::FinalizeInvoicesJob.perform_later } }

        expect(invoice.reload).to have_attributes(status: "finalized", prepaid_credit_before_tax_amount_cents: 6_000,
          prepaid_credit_amount_cents: 0, total_amount_cents: 4_000)
        expect(invoice.fees.sole.precise_wallet_coverage_before_tax_amount_cents).to eq(6_000)
        expect(wallet_transactions("invoice_application").size).to eq(1)
      end

      context "with a credit note issued on the draft" do
        let(:top_up_credit) { "80" }
        let(:plan_tax) { create(:tax, organization:, rate: 20) }
        let(:invoice) { customer.invoices.sole }
        let(:amounts) { {credit_amount_cents: 10_000 + 2_000} }

        def finalize_draft
          travel_to(Time.zone.parse("2026-10-03 01:00:00")) { clock_job { Clock::FinalizeInvoicesJob.perform_later } }
          invoice.reload
        end

        before do
          travel_to(Time.zone.parse("2026-10-01 09:00:00")) do
            api_call do
              post_with_token(organization, "/api/v1/credit_notes", {credit_note: {
                invoice_id: invoice.id, reason: "duplicated_charge", **amounts,
                items: [{fee_id: invoice.fees.sole.id, amount_cents: 10_000}]
              }})
            end
          end
        end

        context "when the draft fee no longer matches the billing period" do
          include GraphQLHelper

          before do
            fee = invoice.fees.sole
            fee.update!(properties: fee.properties.merge("from_datetime" => (started_at - 2.months).iso8601))
          end

          let(:membership) { create(:membership, organization:) }

          it "fails the finalization job and keeps the original draft credit attached" do
            item = invoice.credit_notes.sole.items.sole
            fee_id = item.fee_id

            expect { Invoices::FinalizeJob.perform_now(invoice) }.to raise_error(BaseService::ValidationFailure) do |error|
              expect(error.messages).to eq(base: ["credit_note_fee_not_matched"])
            end
            expect(invoice.reload).to be_draft
            expect(item.reload.fee_id).to eq(fee_id)
          end

          %w[v1 v2].each do |version|
            it "returns a validation error through REST #{version}" do
              put_with_token(organization, "/api/#{version}/invoices/#{invoice.id}/finalize")

              expect(response).to have_http_status(:unprocessable_content)
              expect(response.body).to include("credit_note_fee_not_matched")
              expect(invoice.reload).to be_draft
            end
          end

          it "returns a validation error through GraphQL" do
            result = execute_graphql(
              current_user: membership.user, current_organization: organization, permissions: "invoices:update",
              query: "mutation($input: FinalizeInvoiceInput!) { finalizeInvoice(input: $input) { id } }",
              variables: {input: {id: invoice.id}}
            )

            expect(result.dig("errors", 0, "extensions", "status")).to eq(422)
            expect(result.dig("errors", 0, "extensions", "details")).to eq("base" => ["credit_note_fee_not_matched"])
            expect(invoice.reload).to be_draft
          end
        end

        it "credits only the remaining fee and its VAT after finalization" do
          note = invoice.credit_notes.sole
          item = note.items.sole
          api_call { put_with_token(organization, "/api/v2/invoices/#{invoice.id}/refresh") }
          expect(item.reload.fee_id).to eq(invoice.reload.fees.sole.id)
          expect(note.reload).to have_attributes(status: "draft", total_amount_cents: 12_000)
          expect(wallet_transactions("invoice_application")).to be_empty

          finalize_draft
          expect(invoice).to have_attributes(status: "finalized", total_amount_cents: 2_000 + 400)
          expect(note.reload).to have_attributes(status: "finalized", taxes_amount_cents: 400,
            credit_amount_cents: 2_400, balance_amount_cents: 2_400, total_amount_cents: 2_400)
          expect(note.items.pluck(:fee_id, :amount_cents)).to eq([[invoice.fees.sole.id, 10_000]])
          expect(note.applied_taxes.pluck(:base_amount_cents, :amount_cents)).to eq([[10_000 - 8_000, 400]])
        end

        it "waits for VIES and publishes the recalculated credit once" do
          customer.billing_entity.update!(eu_tax_management: true)
          check = create(:pending_vies_check, customer:)
          finalize_draft
          note = invoice.credit_notes.sole
          expect(invoice).to be_tax_pending
          expect(note).to have_attributes(status: "draft", total_amount_cents: 12_000)

          check.destroy!
          create(:webhook_endpoint, organization:)
          expect do
            2.times { Invoices::FinalizePendingViesInvoiceService.call!(invoice: invoice.reload) }
          end.to have_enqueued_job(SendWebhookJob).with("credit_note.created", note).once
          expect(note.reload).to have_attributes(status: "finalized", balance_amount_cents: 2_000 + 400, taxes_amount_cents: 400)
          expect(note.items.sole.fee_id).to eq(invoice.reload.fees.sole.id)
        end

        context "with an offset instead of credit" do
          let(:amounts) { {offset_amount_cents: 10_000 + 2_000} }

          it "reduces the settlement without creating spendable credit" do
            finalize_draft
            note = invoice.credit_notes.sole
            expect(note).to have_attributes(offset_amount_cents: 2_000 + 400, balance_amount_cents: 0)
            expect(note.invoice_settlements.sole.amount_cents).to eq(note.offset_amount_cents)
          end
        end

        context "with full wallet coverage" do
          let(:top_up_credit) { "100" }

          it "leaves no available credit or tax" do
            finalize_draft
            note = invoice.credit_notes.sole
            expect(note).to have_attributes(credit_amount_cents: 0, balance_amount_cents: 0, taxes_amount_cents: 0, total_amount_cents: 0)
            expect(note.items.sole.fee_id).to eq(invoice.fees.sole.id)
          end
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
