# frozen_string_literal: true

require "rails_helper"

RSpec.describe Api::V2::InvoicesController do
  let(:organization) { create(:organization, feature_flags: ["product_catalog"]) }
  let(:customer) { create(:customer, organization:) }
  let(:contract_invoice) { create(:invoice, organization:, customer:, invoice_type: :contract) }
  let(:legacy_invoice) { create(:invoice, organization:, customer:) }

  describe "GET /api/v2/invoices" do
    subject { get_with_token(organization, "/api/v2/invoices", params) }

    let(:params) { {} }

    before do
      contract_invoice
      legacy_invoice
    end

    include_examples "requires API permission", "invoice", "read"

    it "renders the list timestamps to the microsecond" do
      subject

      expect(json[:invoices].sole.values_at(:created_at, :updated_at)).to all(match(/\.\d{6}Z\z/))
    end

    it "lists the catalog invoices only" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:invoices].sole).to include(lago_id: contract_invoice.id, invoice_type: "contract", external_customer_id: customer.external_id)
      expect(json[:invoices].sole).not_to include(:fees, :applied_wallet_credits)
      expect(json[:meta]).to eq(next_cursor: nil, prev_cursor: nil)
    end

    it_behaves_like "a cursor paginated v2 endpoint", collection: :invoices, model: Invoice, sort: Api::V2::InvoiceIndex::SORT do
      let(:paginated_path) { "/api/v2/invoices" }
      let(:create_paginated_record) { ->(created_at) { create(:invoice, organization:, customer:, invoice_type: :contract, created_at:) } }
    end

    it_behaves_like "a v2 list filtered on created_at", collection: :invoices do
      let(:filtered_path) { "/api/v2/invoices" }
      let(:create_filtered_record) { ->(created_at) { create(:invoice, organization:, customer:, invoice_type: :contract, created_at:) } }
    end

    [{per_page: 1_000_000_000}, {page: 0}].each do |offset_params|
      context "with #{offset_params.keys.sole}, which the cursor replaces" do
        let(:params) { offset_params }

        it "returns a pagination error instead of the v1 page checks" do
          subject

          expect(response).to have_http_status(:bad_request)
          expect(json[:code]).to eq("invalid_pagination_parameter")
          expect(json[:details]).to eq([{code: "replaced_by_cursor", field: offset_params.keys.sole.to_s, meta: {}}])
        end
      end
    end

    context "with filters" do
      let(:params) { {invoice_type: "advance_fees", billing_entity_codes: [billing_entity.code], statuses: ["finalized"]} }
      let(:billing_entity) { create(:billing_entity, organization:) }
      let(:advance_fees_invoice) { create(:invoice, organization:, customer:, billing_entity:, invoice_type: :advance_charges) }
      let(:contract_rate_card) { create(:contract_rate_card, organization:, contract: create(:contract, organization:, customer:)) }
      let(:rate_card_rate) { create(:rate_card_rate, organization:, rate_card: contract_rate_card.rate_card) }

      before do
        [advance_fees_invoice, create(:invoice, organization:, customer:, invoice_type: :advance_charges)].each do |invoice|
          create(:fee, invoice:, subscription: nil, fee_type: :product, invoiceable: contract_rate_card.rate_card.product,
            contract: contract_rate_card.contract, contract_rate_card:, rate_card_rate:)
        end
      end

      it "passes them to the query" do
        subject

        expect(json[:invoices].map { it[:lago_id] }).to eq([advance_fees_invoice.id])
        expect(json[:invoices].sole[:invoice_type]).to eq("advance_fees")
      end
    end

    context "with a credit purchase invoice" do
      let(:credit_purchase_invoice) { create(:invoice, :credit_purchase, organization:, customer:) }

      before { credit_purchase_invoice }

      it "lists it with the catalog invoices" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:invoices].map { it[:lago_id] }).to match_array([contract_invoice.id, credit_purchase_invoice.id])
        expect(json[:invoices].find { it[:lago_id] == credit_purchase_invoice.id }).to include(invoice_type: "credit_purchase")
      end

      context "with the credit_purchase invoice type filter" do
        let(:params) { {invoice_type: "credit_purchase"} }

        it "lists the credit purchase invoices only" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:invoices].map { it[:lago_id] }).to eq([credit_purchase_invoice.id])
        end
      end

      context "when it is hidden" do
        let(:credit_purchase_invoice) { create(:invoice, :credit_purchase, :open, organization:, customer:) }

        it "leaves it out of the list" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:invoices].map { it[:lago_id] }).to eq([contract_invoice.id])
        end
      end
    end

    %i[external_customer_id customer_external_id].each do |filter|
      context "with the #{filter} filter" do
        let(:params) { {filter => customer.external_id} }

        before { create(:invoice, organization:, customer: create(:customer, organization:), invoice_type: :contract) }

        it "lists the catalog invoices of that customer only" do
          subject

          expect(json[:invoices].map { it[:lago_id] }).to eq([contract_invoice.id])
        end
      end
    end

    context "with an invoice type v2 does not serve" do
      let(:params) { {invoice_type: "subscription"} }

      it "returns a validation error" do
        subject

        expect(response).to have_http_status(:unprocessable_entity)
        expect(json).to eq(
          code: "validation_errors",
          details: [{code: "value_is_invalid", field: "invoice_type", meta: {allowed_values: %w[contract advance_fees credit_purchase]}}]
        )
      end
    end

    context "with an unknown billing entity code" do
      let(:params) { {billing_entity_codes: [organization.default_billing_entity.code, "unknown"]} }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("billing_entity")
      end
    end

    context "when the organization is not on the product catalog", product_catalog: false do
      let(:organization) { create(:organization) }

      it "returns a forbidden error" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json[:code]).to eq("feature_unavailable")
      end
    end
  end

  describe "GET /api/v2/invoices/:id" do
    subject { get_with_token(organization, "/api/v2/invoices/#{invoice_id}") }

    let(:invoice_id) { contract_invoice.id }

    include_examples "requires API permission", "invoice", "read"

    context "with timestamps between two seconds" do
      let(:contract_invoice) { create(:invoice, organization:, customer:, invoice_type: :contract, created_at: Time.zone.parse("2026-10-01T08:30:00.123456Z")) }

      it "returns them to the microsecond" do
        subject

        expect(json[:invoice][:created_at]).to eq("2026-10-01T08:30:00.123456Z")
      end
    end

    it "returns the flat invoice" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:invoice]).to include(lago_id: contract_invoice.id, invoice_type: "contract",
        wallet_credits_before_tax_amount_cents: 0, wallet_credits_after_tax_amount_cents: 0)
      expect(json[:invoice]).not_to include(:fees, :applied_taxes, :customer, :contracts, :applied_wallet_credits,
        :wallet_credit_before_tax_amount_cents, :wallet_credit_after_tax_amount_cents)
    end

    context "when the invoice is a credit purchase invoice" do
      let(:credit_purchase_invoice) { create(:invoice, :credit_purchase, organization:, customer:) }
      let(:invoice_id) { credit_purchase_invoice.id }

      it "returns the invoice" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:invoice]).to include(lago_id: credit_purchase_invoice.id, invoice_type: "credit_purchase")
        expect(json[:invoice]).not_to include(:wallet_credits_before_tax_amount_cents, :wallet_credits_after_tax_amount_cents)
      end

      context "when it is hidden" do
        let(:credit_purchase_invoice) { create(:invoice, :credit_purchase, :open, organization:, customer:) }

        it "returns a not found error" do
          subject

          expect(response).to be_v2_not_found_error("invoice")
        end
      end
    end

    context "when the invoice is a legacy one" do
      let(:invoice_id) { legacy_invoice.id }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("invoice")
      end
    end

    context "when the invoice belongs to another organization" do
      let(:invoice_id) { create(:invoice, invoice_type: :contract).id }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("invoice")
      end
    end
  end

  describe "expansions" do
    subject { get_with_token(organization, "/api/v2/invoices/#{invoice_id}", {expands: names}) }

    let(:invoice_id) { contract_invoice.id }
    let(:names) { allowed_expansion_names }
    let(:allowed_expansion_names) { %w[fees applied_taxes customer contracts applied_invoice_custom_sections error_details applied_wallet_credits] }
    let(:contract_rate_card) { create(:contract_rate_card, organization:, contract: create(:contract, organization:, customer:)) }
    let(:rate_card_rate) { create(:rate_card_rate, organization:, rate_card: contract_rate_card.rate_card) }
    let(:fee_attributes) do
      {
        invoice: contract_invoice,
        subscription: nil,
        fee_type: :product,
        invoiceable: contract_rate_card.rate_card.product,
        contract: contract_rate_card.contract,
        contract_rate_card:,
        rate_card_rate:
      }
    end
    let(:fee) { create(:fee, fee_attributes) }
    let(:applied_tax) { create(:invoice_applied_tax, invoice: contract_invoice) }

    before do
      fee
      applied_tax
    end

    it "embeds each requested record after the invoice" do
      subject

      expect(response).to have_http_status(:ok)
      expect(json[:invoice].keys.last(names.size)).to eq(names.map(&:to_sym))
      expect(json[:invoice][:fees].map { it[:lago_id] }).to eq([fee.id])
      expect(json[:invoice][:fees].sole).not_to have_key(:applied_taxes)
      expect(json[:invoice][:applied_taxes].map { it[:lago_id] }).to eq([applied_tax.id])
      expect(json[:invoice][:customer]).to include(lago_id: customer.id, external_id: customer.external_id)
      expect(json[:invoice][:contracts].map { it[:lago_id] }).to eq([contract_rate_card.contract_id])
      expect(json[:invoice]).to include(applied_invoice_custom_sections: [], error_details: [], applied_wallet_credits: [])
    end

    context "with applied_wallet_credits requested" do
      let(:names) { %w[applied_wallet_credits] }

      it "returns an empty list when no wallet paid the invoice" do
        subject

        expect(response).to have_http_status(:ok)
        expect(json[:invoice][:applied_wallet_credits]).to eq([])
      end

      context "when free and purchased credits from a wallet paid the invoice" do
        let(:customer) { create(:customer, organization:, currency: "USD") }
        let(:contract_invoice) do
          create(:invoice, organization:, customer:, invoice_type: :contract, currency: customer.currency, fees_amount_cents: 5_000,
            sub_total_excluding_taxes_amount_cents: 5_000, sub_total_including_taxes_amount_cents: 5_000,
            prepaid_credit_after_tax_amount_cents: 3_275, total_amount_cents: 1_725)
        end
        let(:fee) do
          create(:fee, **fee_attributes, amount_currency: customer.currency, amount_cents: 5_000, precise_amount_cents: 5_000,
            taxes_amount_cents: 0, taxes_precise_amount_cents: 0, precise_wallet_coverage_after_tax_amount_cents: 3_275)
        end
        let(:wallet) do
          create(:catalog_wallet, organization:, customer:, contract: contract_rate_card.contract, code: "api_credits",
            tax_application: "tax_on_consumption")
        end
        let(:outbound) do
          create(:catalog_wallet_transaction, :invoice_application, organization:, catalog_wallet: wallet, invoice: contract_invoice,
            credit_amount_cents: 3_275)
        end
        let(:free_credit) { create(:catalog_wallet_transaction, organization:, catalog_wallet: wallet, remaining_credit_amount_cents: 8_750) }
        let(:purchased_credit) do
          create(:catalog_wallet_transaction, organization:, catalog_wallet: wallet, purchase_amount_cents: 8_000, remaining_credit_amount_cents: 7_975)
        end
        let(:serialized_wallet_credits) do
          [{
            lago_wallet_id: wallet.id,
            wallet_code: "api_credits",
            tax_application: "tax_on_consumption",
            free_credit_amount: "12.50",
            purchased_credit_amount: "20.25",
            total_credit_amount: "32.75"
          }]
        end

        before do
          create(:catalog_wallet_consumption, organization:, inbound_transaction: free_credit, outbound_transaction: outbound, fee:,
            credit_amount_cents: 1_250)
          create(:catalog_wallet_consumption, organization:, inbound_transaction: purchased_credit, outbound_transaction: outbound, fee:,
            credit_amount_cents: 2_025)
        end

        context "when fees are also requested" do
          let(:names) { %w[fees applied_wallet_credits] }

          it "embeds both expansions" do
            subject

            expect(response).to have_http_status(:ok)
            expect(json[:invoice][:applied_wallet_credits]).to eq(serialized_wallet_credits)
            expect(json[:invoice][:fees].map { it[:lago_id] }).to eq([fee.id])
          end
        end

        context "when the organization has the api_permissions premium integration", :premium do
          let(:api_key) { organization.api_keys.first }
          let(:permissions) { {"invoice" => ["read"]} }

          before do
            organization.update!(premium_integrations: organization.premium_integrations.including("api_permissions"))
            api_key.update!(permissions:)
          end

          it "refuses the expansion for a key that can only read invoices" do
            subject

            expect(response).to have_http_status(:forbidden)
            expect(json).to eq(code: "read_action_not_allowed_for_contract_wallet", details: [])
          end

          context "without the expansion" do
            subject { get_with_token(organization, "/api/v2/invoices/#{invoice_id}") }

            it "returns the invoice to the invoice-only key" do
              subject

              expect(response).to have_http_status(:ok)
              expect(json[:invoice][:lago_id]).to eq(contract_invoice.id)
              expect(json[:invoice]).not_to have_key(:applied_wallet_credits)
            end
          end

          context "when the key can also read contract wallets" do
            let(:permissions) { {"invoice" => ["read"], "contract_wallet" => ["read"]} }

            it "returns the wallet's credit split as decimal strings without including fees" do
              subject

              expect(response).to have_http_status(:ok)
              expect(json[:invoice][:applied_wallet_credits]).to eq(serialized_wallet_credits)
              expect(json[:invoice]).not_to have_key(:fees)
            end
          end
        end
      end
    end

    context "when wallets partially pay the invoice before and after tax" do
      let(:credit_notes_amount_cents) { 0 }
      let(:contract_invoice) do
        create(:invoice, organization:, customer:, invoice_type: :contract,
          fees_amount_cents: 2_000, prepaid_credit_before_tax_amount_cents: 1_000,
          sub_total_excluding_taxes_amount_cents: 1_000, taxes_amount_cents: 200, credit_notes_amount_cents:,
          sub_total_including_taxes_amount_cents: 1_200, prepaid_credit_after_tax_amount_cents: 500,
          total_amount_cents: 700 - credit_notes_amount_cents)
      end
      let(:fee) do
        create(:fee, **fee_attributes, amount_cents: 2_000, precise_amount_cents: 2_000, taxes_amount_cents: 200,
          precise_wallet_coverage_before_tax_amount_cents: 1_000, precise_credit_notes_amount_cents: credit_notes_amount_cents,
          precise_wallet_coverage_after_tax_amount_cents: 500)
      end

      it "returns the same amount breakdown on the invoice and its only fee" do
        subject

        amounts = {
          wallet_credits_before_tax_amount_cents: 1_000,
          sub_total_excluding_taxes_amount_cents: 1_000,
          taxes_amount_cents: 200,
          sub_total_including_taxes_amount_cents: 1_000 + 200,
          credit_notes_amount_cents: 0,
          wallet_credits_after_tax_amount_cents: 500,
          total_amount_cents: 2_000 - 1_000 + 200 - 500
        }
        expect(json[:invoice]).to include(amounts.merge(total_due_amount_cents: 700))
        expect(json[:invoice][:fees].sole).to include(amounts)
        expect(json[:invoice][:fees].sole).not_to have_key(:total_after_credits_amount_cents)
      end

      context "when a credit note also pays part of the invoice" do
        let(:credit_notes_amount_cents) { 100 }

        it "shows the applied credit note and deducts it from both totals" do
          subject

          amounts = {sub_total_including_taxes_amount_cents: 1_200, credit_notes_amount_cents: 100,
                     total_amount_cents: 1_200 - 100 - 500}
          expect(json[:invoice]).to include(amounts)
          expect(json[:invoice][:fees].sole).to include(amounts)
        end
      end
    end

    context "when a card payment settles the invoice after wallet credit" do
      let(:contract_invoice) do
        create(:invoice, organization:, customer:, invoice_type: :contract, payment_status: :succeeded,
          fees_amount_cents: 10_000, prepaid_credit_before_tax_amount_cents: 5_000,
          sub_total_excluding_taxes_amount_cents: 5_000, taxes_amount_cents: 1_000,
          sub_total_including_taxes_amount_cents: 6_000, total_amount_cents: 6_000, total_paid_amount_cents: 6_000)
      end
      let(:fee) do
        create(:fee, **fee_attributes, amount_cents: 10_000, precise_amount_cents: 10_000,
          precise_wallet_coverage_before_tax_amount_cents: 5_000, taxes_amount_cents: 1_000)
      end

      it "keeps the fee total after credits separate from the outstanding invoice balance" do
        subject

        expect(json[:invoice][:total_due_amount_cents]).to eq(0)
        line = json[:invoice][:fees].sole
        expect(line).to include(total_amount_cents: 10_000 - 5_000 + 1_000)
        expect(line).not_to include(:total_due_amount_cents, :total_after_credits_amount_cents)
      end
    end

    context "with more fees than an expansion holds" do
      let(:names) { %w[fees] }

      before do
        stub_const("#{described_class}::MAX_EXPANDED_FEES", 1)
        create(:fee, fee_attributes)
      end

      it "points to the fee list instead" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json).to eq(
          code: "expansion_too_large",
          details: [{code: "expansion_too_large", field: "expands", meta: {invalid_values: ["fees"], max_items: 1}}]
        )
      end

      context "when the fees are not requested" do
        let(:names) { %w[applied_taxes] }

        it "returns the invoice" do
          subject

          expect(response).to have_http_status(:ok)
          expect(json[:invoice]).not_to have_key(:fees)
        end
      end
    end

    context "when the invoice is a credit purchase invoice" do
      let(:credit_purchase_invoice) { create(:invoice, :credit_purchase, organization:, customer:) }
      let(:invoice_id) { credit_purchase_invoice.id }
      let(:names) { %w[fees contracts] }
      let(:wallet_contract) { create(:contract, organization:, customer:) }
      let(:wallet) { create(:catalog_wallet, organization:, customer:, contract: wallet_contract, code: "api_credits") }
      let(:entry) { create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: wallet, purchase_amount_cents: 8_000) }
      let(:purchase_fee) do
        create(:credit_purchase_fee, invoice: credit_purchase_invoice, wallet_transaction: entry, amount_cents: 8_000, units: 100)
      end

      before { purchase_fee }

      it "expands its purchase fee, with no contract" do
        subject

        expect(response).to have_http_status(:ok)
        expect(json[:invoice][:fees].sole).to include(
          lago_id: purchase_fee.id,
          fee_type: "credit_purchase",
          lago_contract_id: wallet_contract.id,
          external_contract_id: wallet_contract.external_id,
          lago_wallet_id: wallet.id,
          wallet_code: "api_credits",
          lago_wallet_transaction_id: entry.id,
          amount_cents: 8_000
        )
        expect(json[:invoice][:contracts]).to eq([])
      end

      context "with more fees than an expansion holds" do
        let(:names) { %w[fees] }

        before { stub_const("#{described_class}::MAX_EXPANDED_FEES", 0) }

        it "counts its purchase fee" do
          subject

          expect(response).to have_http_status(:bad_request)
          expect(json[:code]).to eq("expansion_too_large")
        end
      end
    end

    context "when a catalog invoice of another type also holds a legacy fee" do
      let(:contract_invoice) { create(:invoice, organization:, customer:, invoice_type: :subscription) }
      let(:names) { %w[fees] }

      before do
        stub_const("#{described_class}::MAX_EXPANDED_FEES", 1)
        create(:fee, invoice: contract_invoice)
      end

      it "counts and expands its product fees only" do
        subject

        expect(response).to have_http_status(:ok)
        expect(json[:invoice][:fees].map { it[:lago_id] }).to eq([fee.id])
      end
    end

    context "with a name the invoice does not declare" do
      let(:names) { %w[fees subscriptions] }

      it "returns an invalid_expand error listing the invoice expansions" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json).to eq(
          code: "invalid_expand",
          details: [{code: "invalid_expand", field: "expands", meta: {invalid_values: %w[subscriptions], allowed_values: allowed_expansion_names}}]
        )
      end
    end

    context "when listing invoices" do
      subject { get_with_token(organization, "/api/v2/invoices", {expands: %w[fees applied_wallet_credits], limit: 0}) }

      it "refuses the expansion before reading the pagination" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json[:details]).to eq([{code: "action_not_expandable", field: "expands", meta: {invalid_values: %w[fees applied_wallet_credits]}}])
      end
    end

    context "when voiding the invoice" do
      subject { post_with_token(organization, "/api/v2/invoices/#{contract_invoice.id}/void?expands[]=applied_wallet_credits") }

      it "refuses the expansion before voiding it" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json[:code]).to eq("expand_not_supported")
        expect(contract_invoice.reload).to be_finalized
      end
    end

    context "when the invoice is a legacy one" do
      let(:invoice_id) { legacy_invoice.id }
      let(:names) { %w[bogus] }

      it "validates the expansion before looking up the invoice" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json[:code]).to eq("invalid_expand")
      end
    end
  end

  describe "POST /api/v2/invoices/:id/void" do
    subject { post_with_token(organization, "/api/v2/invoices/#{invoice_id}/void", params) }

    let(:invoice) { create(:invoice, status:, payment_status: :pending, customer:, organization:, invoice_type: :contract) }
    let(:invoice_id) { invoice.id }
    let(:status) { :finalized }
    let(:params) { {} }
    let(:contract_rate_card) do
      create(:contract_rate_card, organization:, contract: create(:contract, organization:, customer:))
    end
    let(:rate_card_rate) { create(:rate_card_rate, organization:, rate_card: contract_rate_card.rate_card) }

    before do
      create(:fee, invoice:, subscription: nil, fee_type: :product,
        invoiceable: contract_rate_card.rate_card.product, contract: contract_rate_card.contract, contract_rate_card:, rate_card_rate:)
    end

    include_examples "requires API permission", "invoice", "write"

    it "voids the contract invoice and returns it" do
      subject

      expect(response).to have_http_status(:success)
      expect(invoice.reload).to be_voided
      expect(json[:invoice]).to include(lago_id: invoice.id, status: "voided", invoice_type: "contract")
      expect(json[:invoice]).not_to include(:subscriptions, :fees)
    end

    context "when the invoice does not exist" do
      let(:invoice_id) { SecureRandom.uuid }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("invoice")
      end
    end

    context "when the invoice is a legacy one" do
      let(:invoice_id) { legacy_invoice.id }

      it "returns a not found error without voiding it" do
        subject

        expect(response).to be_v2_not_found_error("invoice")
        expect(legacy_invoice.reload).to be_finalized
      end
    end

    context "when the invoice is a draft" do
      let(:status) { :draft }

      it "returns a not voidable error" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "not_voidable", details: [])
        expect(invoice.reload).to be_draft
      end
    end

    context "when the invoice is already voided" do
      let(:status) { :voided }

      it "returns a not voidable error" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "not_voidable", details: [])
        expect(invoice.reload).to be_voided
        expect(invoice.credit_notes).to be_empty
      end
    end

    context "when the credit note void fails", :premium do
      let(:params) { {generate_credit_note: true} }
      let(:invoice) do
        create(
          :invoice,
          status:,
          payment_status: :pending,
          customer:,
          organization:,
          fees_amount_cents: 200,
          taxes_amount_cents: 2,
          sub_total_excluding_taxes_amount_cents: 200,
          sub_total_including_taxes_amount_cents: 202,
          total_amount_cents: 202
        )
      end

      before do
        allow(CreditNotes::VoidService).to receive(:call)
          .and_return(CreditNotes::VoidService::Result.new.not_allowed_failure!(code: "no_voidable_amount"))
      end

      it "returns a not allowed error and keeps the invoice finalized" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "no_voidable_amount", details: [])
        expect(invoice.reload).to be_finalized
        expect(invoice.credit_notes).to be_empty
      end
    end

    context "when the organization is not on the product catalog", product_catalog: false do
      let(:organization) { create(:organization) }

      it "returns a forbidden error" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json[:code]).to eq("feature_unavailable")
        expect(invoice.reload).to be_finalized
      end
    end
  end

  describe "POST /api/v2/invoices/:id/download_pdf" do
    subject { post_with_token(organization, "/api/v2/invoices/#{invoice_id}/download_pdf") }

    let(:invoice) { create(:invoice, organization:, customer:, invoice_type: :contract, status:) }
    let(:invoice_id) { invoice.id }
    let(:status) { :finalized }

    include_examples "requires API permission", "invoice", "write"

    it "generates the pdf asynchronously" do
      subject

      expect(response).to have_http_status(:accepted)
      expect(response.body).to be_empty
      expect(Invoices::GeneratePdfJob).to have_been_enqueued.with(invoice)
    end

    context "when the pdf is already generated" do
      before do
        invoice.file.attach(
          io: StringIO.new(File.read(Rails.root.join("spec/fixtures/blank.pdf"))),
          filename: "invoice.pdf",
          content_type: "application/pdf"
        )
      end

      it "returns the invoice without regenerating it" do
        subject

        expect(response).to have_http_status(:ok)
        expect(json[:invoice]).to include(lago_id: invoice.id, invoice_type: "contract")
        expect(json[:invoice][:pdf_url]).to be_present
        expect(json[:invoice]).not_to have_key(:fees)
        expect(Invoices::GeneratePdfJob).not_to have_been_enqueued
      end
    end

    context "when the invoice is a draft" do
      let(:status) { :draft }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("invoice")
      end
    end

    context "when the invoice is a legacy one" do
      let(:invoice_id) { legacy_invoice.id }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("invoice")
        expect(Invoices::GeneratePdfJob).not_to have_been_enqueued
      end
    end
  end

  describe "POST /api/v2/invoices/:id/resend_email" do
    subject { post_with_token(organization, "/api/v2/invoices/#{invoice_id}/resend_email", params) }

    let(:invoice) { create(:invoice, organization:, customer:, invoice_type: :contract, status: :finalized, fees_amount_cents: 1_000) }
    let(:invoice_id) { invoice.id }
    let(:params) { {to: ["custom@example.com"], cc: ["cc@example.com"], bcc: ["bcc@example.com"]} }

    before { customer.billing_entity.update!(email: "billing@example.com") }

    include_examples "requires API permission", "invoice", "write"

    it "resends the invoice email", :premium do
      expect { subject }.to have_enqueued_mail(InvoiceMailer, :created)
        .with(params: {invoice:, resend: true, to: ["custom@example.com"], cc: ["cc@example.com"], bcc: ["bcc@example.com"]}, args: [])

      expect(response).to have_http_status(:success)
      expect(response.body).to be_empty
    end

    context "without a premium license" do
      it "returns a forbidden error" do
        expect { subject }.not_to have_enqueued_mail(InvoiceMailer, :created)

        expect(response).to have_http_status(:forbidden)
        expect(json[:code]).to eq("premium_license_required")
      end
    end

    context "when recipients have an invalid email format", :premium do
      let(:params) { {to: ["not-an-email"], cc: ["cc@example.com"], bcc: ["also-not-an-email"]} }

      it "returns a token code per field, without the addresses" do
        expect { subject }.not_to have_enqueued_mail(InvoiceMailer, :created)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(
          code: "validation_errors",
          details: [
            {code: "invalid_email_format", field: "to", meta: {}},
            {code: "invalid_email_format", field: "bcc", meta: {}}
          ]
        )
      end
    end

    context "when the billing entity has no email", :premium do
      before { customer.billing_entity.update!(email: nil) }

      it "returns the refusal on base" do
        expect { subject }.not_to have_enqueued_mail(InvoiceMailer, :created)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "validation_errors", details: [{code: "billing_entity_email_not_configured", field: "base", meta: {}}])
      end
    end

    context "when the invoice is a legacy one", :premium do
      let(:invoice_id) { legacy_invoice.id }

      it "returns a not found error" do
        expect { subject }.not_to have_enqueued_mail(InvoiceMailer, :created)

        expect(response).to be_v2_not_found_error("invoice")
      end
    end
  end

  describe "POST /api/v2/invoices/:id/retry_taxes" do
    subject { post_with_token(organization, "/api/v2/invoices/#{invoice_id}/retry_taxes") }

    let(:invoice) { create(:invoice, organization:, customer:, invoice_type: :contract, status:) }
    let(:invoice_id) { invoice.id }
    let(:status) { :failed }

    include_examples "requires API permission", "invoice", "write"

    it "reopens the failed invoice and returns it" do
      subject

      expect(response).to have_http_status(:success)
      expect(invoice.reload).to be_pending
      expect(json[:invoice]).to include(lago_id: invoice.id, status: "pending", invoice_type: "contract")
      expect(json[:invoice]).not_to have_key(:fees)
      expect(Invoices::ProviderTaxes::PullTaxesAndApplyJob).to have_been_enqueued.with(invoice:)
    end

    context "when the invoice is not failed" do
      let(:status) { :finalized }

      it "returns a not allowed error" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "invalid_status", details: [])
        expect(invoice.reload).to be_finalized
      end
    end

    context "when the invoice is a legacy one" do
      let(:invoice_id) { legacy_invoice.id }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("invoice")
        expect(Invoices::ProviderTaxes::PullTaxesAndApplyJob).not_to have_been_enqueued
      end
    end
  end

  describe "POST /api/v2/invoices/:id/retry_payment" do
    subject { post_with_token(organization, "/api/v2/invoices/#{invoice_id}/retry_payment", params) }

    let(:invoice_id) { contract_invoice.id }
    let(:params) { {payment_method: {payment_method_type: "manual"}} }
    let(:retry_result) { Invoices::Payments::RetryService::Result.new }

    before { allow(Invoices::Payments::RetryService).to receive(:call).and_return(retry_result) }

    include_examples "requires API permission", "invoice", "write"

    it "retries the payment with the given payment method" do
      subject

      expect(response).to have_http_status(:success)
      expect(response.body).to be_empty
      expect(Invoices::Payments::RetryService).to have_received(:call)
        .with(invoice: contract_invoice, payment_method_params: {payment_method_type: "manual"}, validate_payment_method: true)
    end

    context "when the payment method is invalid" do
      let(:retry_result) do
        Invoices::Payments::RetryService::Result.new.validation_failure!(errors: {payment_method: ["invalid_payment_method"]})
      end

      it "returns a validation error" do
        subject

        expect(response).to have_http_status(:unprocessable_entity)
        expect(json).to eq(code: "validation_errors", details: [{code: "invalid_payment_method", field: "payment_method", meta: {}}])
      end
    end

    context "when the payment cannot be retried" do
      let(:retry_result) { Invoices::Payments::RetryService::Result.new.not_allowed_failure!(code: "invalid_status") }

      it "returns a not allowed error" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "invalid_status", details: [])
      end
    end

    context "when the invoice is a legacy one" do
      let(:invoice_id) { legacy_invoice.id }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("invoice")
        expect(Invoices::Payments::RetryService).not_to have_received(:call)
      end
    end
  end

  describe "PUT /api/v2/invoices/:id/finalize" do
    subject { put_with_token(organization, "/api/v2/invoices/#{invoice_id}/finalize") }

    let(:invoice) { create(:invoice, organization:, customer:, invoice_type: :contract, status:) }
    let(:invoice_id) { invoice.id }
    let(:status) { :draft }
    let(:finalize_result) { Invoices::RefreshDraftAndFinalizeService::Result.new.tap { it.invoice = invoice } }

    before { allow(Invoices::RefreshDraftAndFinalizeService).to receive(:call).and_return(finalize_result) }

    include_examples "requires API permission", "invoice", "write"

    it "finalizes the draft and returns it" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:invoice]).to include(lago_id: invoice.id, invoice_type: "contract")
      expect(json[:invoice]).not_to have_key(:fees)
      expect(Invoices::RefreshDraftAndFinalizeService).to have_received(:call).with(invoice:)
    end

    context "when the invoice cannot be finalized" do
      let(:finalize_result) { Invoices::RefreshDraftAndFinalizeService::Result.new.forbidden_failure!(code: "cannot_finalize_with_pending_taxes") }

      it "returns a forbidden error" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json[:code]).to eq("cannot_finalize_with_pending_taxes")
      end
    end

    context "when the invoice is not a draft" do
      let(:status) { :finalized }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("invoice")
        expect(Invoices::RefreshDraftAndFinalizeService).not_to have_received(:call)
      end
    end

    context "when the invoice is a legacy one" do
      let(:invoice_id) { create(:invoice, :draft, organization:, customer:).id }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("invoice")
        expect(Invoices::RefreshDraftAndFinalizeService).not_to have_received(:call)
      end
    end
  end

  describe "PUT /api/v2/invoices/:id/refresh" do
    subject { put_with_token(organization, "/api/v2/invoices/#{invoice_id}/refresh") }

    let(:invoice) { create(:invoice, :draft, organization:, customer:, invoice_type: :contract) }
    let(:invoice_id) { invoice.id }
    let(:refresh_result) { Invoices::RefreshDraftService::Result.new.tap { it.invoice = invoice } }

    before { allow(Invoices::RefreshDraftService).to receive(:call).and_return(refresh_result) }

    include_examples "requires API permission", "invoice", "write"

    it "refreshes the draft and returns it" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:invoice]).to include(lago_id: invoice.id, invoice_type: "contract", status: "draft")
      expect(json[:invoice]).not_to have_key(:fees)
      expect(Invoices::RefreshDraftService).to have_received(:call).with(invoice:)
    end

    context "when the invoice cannot be refreshed" do
      let(:refresh_result) { Invoices::RefreshDraftService::Result.new.forbidden_failure! }

      it "returns a forbidden error" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json[:code]).to eq("feature_unavailable")
      end
    end

    context "when the invoice is a legacy one" do
      let(:invoice_id) { legacy_invoice.id }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("invoice")
        expect(Invoices::RefreshDraftService).not_to have_received(:call)
      end
    end
  end

  describe "PUT /api/v2/invoices/:id" do
    subject { put_with_token(organization, "/api/v2/invoices/#{invoice_id}", {invoice: {payment_status:}}) }

    let(:invoice) { create(:invoice, organization:, customer:, invoice_type: :contract) }
    let(:invoice_id) { invoice.id }
    let(:payment_status) { "succeeded" }

    include_examples "requires API permission", "invoice", "write"

    it "updates the payment status and returns the invoice" do
      subject

      expect(response).to have_http_status(:success)
      expect(invoice.reload).to be_payment_succeeded
      expect(json[:invoice]).to include(lago_id: invoice.id, invoice_type: "contract", payment_status: "succeeded")
      expect(json[:invoice]).not_to have_key(:fees)
    end

    context "with an unknown payment status" do
      let(:payment_status) { "paid" }

      it "returns a validation error with the statuses allowed, without updating it" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(
          code: "validation_errors",
          details: [{code: "value_is_invalid", field: "payment_status", meta: {allowed_values: %w[pending succeeded failed]}}]
        )
        expect(invoice.reload).to be_payment_pending
      end
    end

    context "when the invoice is a credit purchase hidden until its payment" do
      let(:invoice) { create(:invoice, :credit_purchase, :open, organization:, customer:) }

      it "returns a not found error without settling it" do
        expect { subject }.not_to change { invoice.reload.attributes }

        expect(response).to be_v2_not_found_error("invoice")
        expect(Invoices::ResolveCreditPurchasePaymentJob).not_to have_been_enqueued
      end
    end

    context "when the invoice is voided" do
      let(:invoice) { create(:invoice, :voided, organization:, customer:, invoice_type: :contract) }

      it "returns a not allowed error without updating it" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "update_on_voided_invoice", details: [])
        expect(invoice.reload).to be_payment_pending
      end
    end

    context "when the invoice is a legacy one" do
      let(:invoice_id) { legacy_invoice.id }

      it "returns a not found error without updating it" do
        subject

        expect(response).to be_v2_not_found_error("invoice")
        expect(legacy_invoice.reload).to be_payment_pending
      end
    end
  end

  describe "DELETE /api/v2/invoices/:id" do
    subject { delete_with_token(organization, "/api/v2/invoices/#{invoice_id}") }

    let(:invoice) { create(:invoice, :draft, organization:, customer:, invoice_type: :contract) }
    let(:invoice_id) { invoice.id }

    include_examples "requires API permission", "invoice", "write"

    it "deletes the draft and returns it" do
      subject

      expect(response).to have_http_status(:success)
      expect(invoice.reload).to be_deleted
      expect(json[:invoice]).to include(lago_id: invoice.id, invoice_type: "contract", status: "deleted")
    end

    context "when the invoice is finalized" do
      let(:invoice) { create(:invoice, organization:, customer:, invoice_type: :contract) }

      it "returns a not allowed error" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "not_deletable", details: [])
        expect(invoice.reload).to be_finalized
      end
    end

    context "when the invoice is a legacy one" do
      let(:legacy_invoice) { create(:invoice, :draft, organization:, customer:) }
      let(:invoice_id) { legacy_invoice.id }

      it "returns a not found error without deleting it" do
        subject

        expect(response).to be_v2_not_found_error("invoice")
        expect(legacy_invoice.reload).to be_draft
      end
    end
  end

  describe "POST /api/v2/invoices/:id/lose_dispute" do
    subject { post_with_token(organization, "/api/v2/invoices/#{invoice_id}/lose_dispute") }

    let(:invoice) { create(:invoice, organization:, customer:, invoice_type: :contract) }
    let(:invoice_id) { invoice.id }

    include_examples "requires API permission", "invoice", "write"

    it "marks the dispute as lost and returns the invoice" do
      freeze_time do
        subject

        expect(response).to have_http_status(:success)
        expect(invoice.reload.payment_dispute_lost_at).to eq(Time.current)
        expect(json[:invoice]).to include(lago_id: invoice.id, payment_dispute_lost_at: Time.current.iso8601(6))
      end
    end

    context "when the invoice is a draft" do
      let(:invoice) { create(:invoice, :draft, organization:, customer:, invoice_type: :contract) }

      it "returns a not allowed error" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "not_disputable", details: [])
        expect(invoice.reload.payment_dispute_lost_at).to be_nil
      end
    end

    context "when the invoice is a legacy one" do
      let(:invoice_id) { legacy_invoice.id }

      it "returns a not found error without marking it" do
        subject

        expect(response).to be_v2_not_found_error("invoice")
        expect(legacy_invoice.reload.payment_dispute_lost_at).to be_nil
      end
    end
  end
end
