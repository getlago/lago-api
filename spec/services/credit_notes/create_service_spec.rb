# frozen_string_literal: true

require "rails_helper"

RSpec.describe CreditNotes::CreateService do
  subject(:create_service) do
    described_class.new(
      invoice:,
      items:,
      description: nil,
      credit_amount_cents:,
      refund_amount_cents:,
      automatic:,
      context:,
      **args
    )
  end

  let_it_be(:organization, refind: true) { create_default(:organization) }
  let_it_be(:customer, refind: true) { create_default(:customer, organization:) }
  let(:args) { {} }

  let(:invoice) do
    create(
      :invoice,
      organization:,
      customer:,
      currency: "EUR",
      fees_amount_cents: 20,
      total_amount_cents: 24,
      total_paid_amount_cents: 6,
      payment_status: :succeeded,
      taxes_rate: 20,
      version_number: 2
    )
  end

  let(:tax) { create(:tax, organization:, rate: 20) }

  let(:automatic) { true }
  let(:context) { nil }
  let(:fee1) { create(:fee, invoice:, amount_cents: 10, taxes_amount_cents: 1, taxes_rate: 20) }
  let(:fee2) { create(:fee, invoice:, amount_cents: 10, taxes_amount_cents: 1, taxes_rate: 20) }
  let(:credit_amount_cents) { 12 }
  let(:refund_amount_cents) { 6 }
  let(:create_default_applied_taxes) { true }
  let(:items) do
    [
      {
        fee_id: fee1.id,
        amount_cents: 10
      },
      {
        fee_id: fee2.id,
        amount_cents: 5
      }
    ]
  end

  before do
    if create_default_applied_taxes
      create(:fee_applied_tax, tax:, fee: fee1)
      create(:fee_applied_tax, tax:, fee: fee2) if fee2
      create(:invoice_applied_tax, tax:, invoice:) if invoice
    end
  end

  describe "#call" do
    subject(:result) { create_service.call }

    let(:credit_note) { subject.credit_note }

    it "creates a credit note" do
      result = create_service.call

      expect(result).to be_success

      credit_note = result.credit_note
      expect(credit_note.invoice).to eq(invoice)
      expect(credit_note.customer).to eq(invoice.customer)
      expect(credit_note.issuing_date.to_s).to eq(Time.zone.today.to_s)

      expect(credit_note.coupons_adjustment_amount_cents).to eq(0)
      expect(credit_note.taxes_amount_cents).to eq(3)
      expect(credit_note.taxes_rate).to eq(20)
      expect(credit_note.applied_taxes.count).to eq(1)

      expect(credit_note.total_amount_currency).to eq(invoice.currency)
      expect(credit_note.total_amount_cents).to eq(18)

      expect(credit_note.credit_amount_currency).to eq(invoice.currency)
      expect(credit_note.credit_amount_cents).to eq(12)
      expect(credit_note.balance_amount_currency).to eq(invoice.currency)
      expect(credit_note.balance_amount_cents).to eq(12)
      expect(credit_note.credit_status).to eq("available")

      expect(credit_note.refund_amount_currency).to eq(invoice.currency)
      expect(credit_note.refund_amount_cents).to eq(6)
      expect(credit_note.refund_status).to eq("pending")

      expect(credit_note).to be_other

      expect(credit_note.items.count).to eq(2)
      item1 = credit_note.items.order(created_at: :asc).first
      expect(item1.fee).to eq(fee1)
      expect(item1.amount_cents).to eq(10)
      expect(item1.amount_currency).to eq(invoice.currency)

      item2 = credit_note.items.order(created_at: :asc).last
      expect(item2.fee).to eq(fee2)
      expect(item2.amount_cents).to eq(5)
      expect(item2.amount_currency).to eq(invoice.currency)
    end

    context "when provider taxes share a code at different rates" do
      let(:create_default_applied_taxes) { false }
      let(:higher_rate_tax) { build(:tax_breakdown_item, name: "Tax", type: "tax", rate: 8.875) }
      let(:zero_rate_tax) { build(:tax_breakdown_item, name: "Tax", type: "tax", rate: 0.0) }
      let(:credit_amount_cents) { 11_011 }
      let(:refund_amount_cents) { 0 }

      let(:invoice) do
        create(
          :invoice,
          organization:,
          customer:,
          currency: "EUR",
          fees_amount_cents: 10_120,
          taxes_amount_cents: 891,
          total_amount_cents: 11_011,
          total_paid_amount_cents: 11_011,
          payment_status: :succeeded,
          taxes_rate: 8.80484,
          version_number: 3
        )
      end

      let(:fee1) do
        create(:fee, invoice:, amount_cents: 10_040, taxes_amount_cents: 891, taxes_rate: 8.875)
      end

      let(:fee2) do
        create(:fee, invoice:, amount_cents: 80, taxes_amount_cents: 0, taxes_rate: 0.0)
      end

      let(:items) do
        [
          {fee_id: fee1.id, amount_cents: fee1.amount_cents},
          {fee_id: fee2.id, amount_cents: fee2.amount_cents}
        ]
      end

      before do
        create(
          :fee_applied_tax,
          :with_provider_tax,
          tax: nil,
          provider_tax_breakdown_object: higher_rate_tax,
          fee: fee1,
          amount_cents: 891
        )
        create(
          :fee_applied_tax,
          :with_provider_tax,
          tax: nil,
          provider_tax_breakdown_object: zero_rate_tax,
          fee: fee2,
          amount_cents: 0
        )
        create(
          :invoice_applied_tax,
          :with_provider_tax,
          tax: nil,
          provider_tax_breakdown_object: higher_rate_tax,
          invoice:,
          fees_amount_cents: 10_040,
          taxable_base_amount_cents: 10_040,
          amount_cents: 891
        )
        create(
          :invoice_applied_tax,
          :with_provider_tax,
          tax: nil,
          provider_tax_breakdown_object: zero_rate_tax,
          invoice:,
          fees_amount_cents: 80,
          taxable_base_amount_cents: 80,
          amount_cents: 0
        )
      end

      it "creates one applied tax per rate with the invoice tax total" do
        expect(result).to be_success
        expect(credit_note.taxes_amount_cents).to eq(invoice.taxes_amount_cents)
        expect(credit_note.applied_taxes.order(:tax_rate).pluck(:tax_code, :tax_rate, :amount_cents)).to eq(
          [["tax", 0.0, 0], ["tax", 8.875, 891]]
        )
      end
    end

    context "when provider taxes differ only by description" do
      let(:create_default_applied_taxes) { false }
      let(:first_tax) { build(:tax_breakdown_item, name: "Tax", type: "state", rate: 10.0) }
      let(:second_tax) { build(:tax_breakdown_item, name: "Tax", type: "county", rate: 10.0) }
      let(:credit_amount_cents) { 220 }
      let(:refund_amount_cents) { 0 }

      let(:invoice) do
        create(
          :invoice,
          organization:,
          customer:,
          currency: "EUR",
          fees_amount_cents: 200,
          taxes_amount_cents: 20,
          total_amount_cents: 220,
          total_paid_amount_cents: 220,
          payment_status: :succeeded,
          taxes_rate: 10,
          version_number: 3
        )
      end

      let(:fee1) { create(:fee, invoice:, amount_cents: 100, taxes_amount_cents: 10, taxes_rate: 10) }
      let(:fee2) { create(:fee, invoice:, amount_cents: 100, taxes_amount_cents: 10, taxes_rate: 10) }
      let(:items) do
        [
          {fee_id: fee1.id, amount_cents: fee1.amount_cents},
          {fee_id: fee2.id, amount_cents: fee2.amount_cents}
        ]
      end

      before do
        create(
          :fee_applied_tax,
          :with_provider_tax,
          tax: nil,
          provider_tax_breakdown_object: first_tax,
          fee: fee1,
          amount_cents: 10
        )
        create(
          :fee_applied_tax,
          :with_provider_tax,
          tax: nil,
          provider_tax_breakdown_object: second_tax,
          fee: fee2,
          amount_cents: 10
        )
        create(
          :invoice_applied_tax,
          :with_provider_tax,
          tax: nil,
          provider_tax_breakdown_object: first_tax,
          invoice:,
          fees_amount_cents: 100,
          taxable_base_amount_cents: 100,
          amount_cents: 10
        )
        create(
          :invoice_applied_tax,
          :with_provider_tax,
          tax: nil,
          provider_tax_breakdown_object: second_tax,
          invoice:,
          fees_amount_cents: 100,
          taxable_base_amount_cents: 100,
          amount_cents: 10
        )
      end

      it "persists one applied tax with the invoice tax total" do
        expect(result).to be_success
        expect(credit_note.applied_taxes.count).to eq(1)
        expect(credit_note.taxes_amount_cents).to eq(invoice.taxes_amount_cents)
      end
    end

    context "when a fee tax has no matching invoice tax" do
      let(:create_default_applied_taxes) { false }

      before do
        create(:fee_applied_tax, tax:, fee: fee1)
      end

      it "returns the apply taxes failure" do
        expect(result).not_to be_success
        expect(result.error.code).to eq("invoice_applied_tax_not_found")
      end
    end

    it "creates a credit note without metadata" do
      result = create_service.call

      expect(result).to be_success
      expect(result.credit_note.reload.metadata).to be_nil
      expect(Metadata::ItemMetadata.count).to eq(0)
    end

    context "with metadata" do
      let(:args) { {metadata: {"key1" => "value1", "key2" => "value2"}} }

      it "creates a credit note with metadata" do
        result = create_service.call

        expect(result).to be_success

        credit_note = result.credit_note.reload
        expect(credit_note.metadata).to be_present
        expect(credit_note.metadata.value).to eq({"key1" => "value1", "key2" => "value2"})
        expect(credit_note.metadata.organization_id).to eq(organization.id)
        expect(credit_note.metadata.owner).to eq(credit_note)
      end

      it "creates ItemMetadata record" do
        expect { create_service.call }.to change(Metadata::ItemMetadata, :count).by(1)
      end
    end

    it "enqueues SegmentTrackJob after commit" do
      expect { subject }.to have_enqueued_job_after_commit(SegmentTrackJob).with do |params|
        expect(params).to match(membership_id: CurrentContext.membership,
          event: "credit_note_issued",
          properties: {
            organization_id: organization.id,
            credit_note_id: credit_note.id,
            invoice_id: invoice.id,
            credit_note_method: "both"
          })
      end
    end

    it "delivers a webhook" do
      expect { subject }.to have_enqueued_job_after_commit(SendWebhookJob).with do |event, job_credit_note|
        expect(event).to eq("credit_note.created")
        expect(job_credit_note).to eq(credit_note)
      end
    end

    it "enqueues a CreditNotes::GenerateDocumentsJob after commit" do
      expect { subject }.to have_enqueued_job_after_commit(CreditNotes::GenerateDocumentsJob).with do |job_credit_note|
        expect(job_credit_note).to eq(credit_note)
      end
    end

    it "delivers an email after commit" do
      expect { subject }.to have_enqueued_job_after_commit(SendEmailJob).with do |email, job_credit_note|
        expect(email).to eq(credit_note.billing_entity.email)
        expect(job_credit_note).to eq(credit_note)
      end
    end

    it "produces an activity log" do
      result = create_service.call

      expect(Utils::ActivityLog).to have_produced("credit_note.created").with(result.credit_note)
    end

    it_behaves_like "syncs credit note" do
      let(:service_call) { subject }
    end

    context "when customer has tax_provider set up" do
      let(:customer) { create(:customer, :with_tax_integration, organization:) }

      it "sync with tax provider after commit" do
        expect { subject }.to have_enqueued_job_after_commit(CreditNotes::ProviderTaxes::ReportJob).with do |**kwargs|
          expect(kwargs[:credit_note]).to eq(credit_note)
        end
      end
    end

    context "when billing_entity does not have right email settings" do
      before { invoice.billing_entity.update!(email_settings: []) }

      it "does not enqueue an SendEmailJob" do
        expect { subject }.not_to have_enqueued_job(SendEmailJob)
      end
    end

    context "with invalid items" do
      let(:credit_amount_cents) { 10 }
      let(:refund_amount_cents) { 15 }
      let(:items) do
        [
          {
            fee_id: fee1.id,
            amount_cents: 10
          },
          {
            fee_id: fee2.id,
            amount_cents: 15
          }
        ]
      end

      it "returns a failed result" do
        result = create_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages.keys).to include(:amount_cents)
        expect(result.error.messages[:amount_cents]).to eq(
          %w[
            higher_than_remaining_fee_amount
          ]
        )
      end
    end

    context "when items are missing" do
      let(:items) {}

      it "returns a failed result" do
        result = create_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages.keys).to include(:items)
        expect(result.error.messages[:items]).to eq(
          %w[
            must_be_an_array
          ]
        )
      end
    end

    context "with a refund, a payment and a succeeded invoice" do
      let(:payment) { create(:payment, payable: invoice, payable_payment_status: "succeeded") }

      before { payment }

      it "enqueues a refund job after commit" do
        expect { subject }.to have_enqueued_job_after_commit(CreditNotes::Refunds::StripeCreateJob).with do |job_credit_note|
          expect(job_credit_note).to eq(credit_note)
        end
      end

      context "when Gocardless provider" do
        let(:gocardless_provider) { create(:gocardless_provider) }
        let(:gocardless_customer) { create(:gocardless_customer) }
        let(:payment) do
          create(
            :payment,
            payable: invoice,
            payable_payment_status: "succeeded",
            payment_provider: gocardless_provider,
            payment_provider_customer: gocardless_customer
          )
        end

        it "enqueues a refund job after commit" do
          expect { subject }.to have_enqueued_job_after_commit(CreditNotes::Refunds::GocardlessCreateJob).with do |job_credit_note|
            expect(job_credit_note).to eq(credit_note)
          end
        end
      end

      context "when the invoice was paid through a payment request" do
        let(:payment_request) { create(:payment_request, :succeeded, customer:, invoices: [invoice]) }
        let(:payment) { create(:payment, payable: payment_request, payable_payment_status: "succeeded") }

        it "enqueues a refund job after commit" do
          expect { subject }.to have_enqueued_job_after_commit(CreditNotes::Refunds::StripeCreateJob).with do |job_credit_note|
            expect(job_credit_note).to eq(credit_note)
          end
        end
      end

      context "when the payment is an x402 payment" do
        let(:payment) { create(:payment, :x402_payment, payable: invoice, amount_cents: 6) }

        it "enqueues no refund job" do
          expect { subject }
            .to not_have_enqueued_job(CreditNotes::Refunds::StripeCreateJob)
            .and not_have_enqueued_job(CreditNotes::Refunds::GocardlessCreateJob)
            .and not_have_enqueued_job(CreditNotes::Refunds::AdyenCreateJob)
        end

        it "delivers the credit note webhook" do
          expect { subject }.to have_enqueued_job_after_commit(SendWebhookJob).with do |event, job_credit_note|
            expect(event).to eq("credit_note.created")
            expect(job_credit_note).to eq(credit_note)
          end
        end
      end

      context "when the invoice payment is not succeeded" do
        let(:payment) { create(:payment, payable: invoice, payable_payment_status: "failed") }

        it "does not enqueue a refund job" do
          expect { subject }.not_to have_enqueued_job(CreditNotes::Refunds::StripeCreateJob)
        end
      end

      context "when credit note does not have refund amount" do
        let(:credit_amount_cents) { 15 }
        let(:refund_amount_cents) { 0 }

        it "does not enqueue a refund job" do
          expect { subject }.not_to have_enqueued_job(CreditNotes::Refunds::StripeCreateJob)
        end
      end
    end

    context "with customer timezone" do
      before { invoice.customer.update!(timezone: "America/Los_Angeles") }

      let(:timestamp) { DateTime.parse("2022-11-25 01:00:00").to_i }

      it "assigns the issuing date in the customer timezone" do
        travel_to(DateTime.parse("2022-11-25 01:00:00")) do
          result = create_service.call

          expect(result.credit_note.issuing_date.to_s).to eq("2022-11-24")
        end
      end
    end

    context "when invoice is not found" do
      let(:invoice) { nil }
      let(:items) { [] }

      it "returns a failure" do
        result = create_service.call

        expect(result).not_to be_success

        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.message).to eq("invoice_not_found")
      end
    end

    context "when invoice is not automatic" do
      let(:automatic) { false }
      let(:credit_amount_cents) { 18 }
      let(:refund_amount_cents) { 0 }

      it "returns a failure" do
        result = create_service.call

        expect(result).not_to be_success

        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("feature_unavailable")
      end

      context "with a valid license", :premium do
        it "returns a success" do
          result = create_service.call
          expect(result).to be_success
        end

        context "when invoice is draft" do
          let(:invoice) do
            create(
              :invoice,
              :draft,
              organization:,
              customer:,
              currency: "EUR",
              fees_amount_cents: 20,
              total_amount_cents: 24,
              payment_status: :succeeded,
              taxes_rate: 20
            )
          end

          it "creates a draft credit note" do
            result = create_service.call

            expect(result).to be_success
            expect(result.credit_note).to be_draft
          end

          it "does not deliver a webhook" do
            create_service.call
            expect(SendWebhookJob).not_to have_been_enqueued.with("credit_note.created", CreditNote)
          end

          it "does not call SegmentTrackJob" do
            expect { subject }.not_to have_enqueued_job(SegmentTrackJob)
          end
        end

        context "when invoice is legacy" do
          let(:invoice) do
            create(
              :invoice,
              currency: "EUR",
              sub_total_excluding_taxes_amount_cents: 20,
              total_amount_cents: 24,
              payment_status: :succeeded,
              taxes_rate: 20,
              version_number: 1
            )
          end

          it "returns a failure" do
            result = create_service.call

            expect(result).not_to be_success

            expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
            expect(result.error.code).to eq("invalid_type_or_status")
          end
        end

        context "when invoice is a credit purchase" do
          let(:invoice) do
            create(
              :invoice,
              :credit_purchase,
              organization:,
              customer:,
              currency: "EUR",
              fees_amount_cents: 20,
              total_amount_cents: 24,
              total_paid_amount_cents: 24,
              payment_status: :succeeded,
              taxes_rate: 20
            )
          end
          let(:fee1) { create(:credit_purchase_fee, invoice:, amount_cents: 20, taxes_amount_cents: 4, taxes_rate: 20) }
          let(:fee2) { nil }
          let(:items) { [{fee_id: fee1.id, amount_cents: 15}] }

          it "returns a failure without creating a credit note" do
            expect { result }.not_to change(CreditNote, :count)

            expect(result).not_to be_success
            expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
            expect(result.error.code).to eq("invalid_type_or_status")
          end
        end
      end
    end

    context "when crediting a contract product fee", :premium do
      before { invoice.organization.enable_feature_flag!(:product_catalog) }

      let(:automatic) { false }
      let(:create_default_applied_taxes) { false }
      let(:credit_amount_cents) { 50 }
      let(:refund_amount_cents) { 0 }
      let(:invoice) do
        create(:invoice, organization:, customer:, invoice_type: :contract, currency: "EUR", fees_amount_cents: 100, status: :finalized,
          total_amount_cents: 100, total_paid_amount_cents: 100, taxes_amount_cents: 0,
          payment_status: :succeeded, version_number: 3)
      end
      let(:contract) { create(:contract, organization:, customer:) }
      let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:) }
      let(:rate_card_rate) { create(:rate_card_rate, organization:, rate_card: contract_rate_card.rate_card) }
      let(:fee1) do
        create(:fee, invoice:, subscription: nil, fee_type: :product, amount_cents: 100, precise_amount_cents: 100, taxes_rate: 0,
          invoiceable: contract_rate_card.rate_card.product, contract:, contract_rate_card:, rate_card_rate:, taxes_amount_cents: 0,
          taxes_precise_amount_cents: 0)
      end
      let(:fee2) { nil }
      let(:items) { [{fee_id: fee1.id, amount_cents: 50}] }

      context "when the product catalog flag is disabled" do
        before { invoice.organization.disable_feature_flag!(:product_catalog) }

        let(:automatic) { true }

        it "rejects automatic credit notes for product fees" do
          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ForbiddenFailure)
          expect(result.error.code).to eq("feature_unavailable")
        end
      end

      context "with a coupon and a before-tax payment" do
        let(:credit_amount_cents) { 50 - 5 - 20 } # half of the fee, coupon and wallet payment

        it "keeps both adjustments separate after reloading the note" do
          invoice.update!(coupons_amount_cents: 10, prepaid_credit_before_tax_amount_cents: 40, sub_total_including_taxes_amount_cents: 100 - 10 - 40,
            total_amount_cents: 100 - 10 - 40, total_paid_amount_cents: 100 - 10 - 40)
          fee1.update!(precise_coupons_amount_cents: 10, precise_wallet_coverage_before_tax_amount_cents: 40)

          expect(result).to be_success
          expect(result.credit_note.reload).to have_attributes(coupons_adjustment_amount_cents: 10 / 2,
            precise_wallet_adjustment_amount_cents: 40 / 2, sub_total_excluding_taxes_amount_cents: credit_amount_cents,
            total_amount_cents: credit_amount_cents, precise_total: credit_amount_cents)
        end
      end

      def issue_estimated_credit(fee, amount)
        items = [{fee_id: fee.id, amount_cents: amount}]
        estimate = CreditNotes::EstimateService.call!(invoice: invoice.reload, items:).credit_note
        args = {items:, credit_amount_cents: estimate.credit_amount_cents}
        preview = described_class.call!(invoice: invoice.reload, **args, context: :preview).credit_note
        note = described_class.call!(invoice: invoice.reload, **args).credit_note.reload

        expect([preview, note]).to all(have_attributes(total_amount_cents: estimate.total_amount_cents, taxes_amount_cents: estimate.taxes_amount_cents,
          coupons_adjustment_amount_cents: estimate.coupons_adjustment_amount_cents, wallet_adjustment_amount_cents: estimate.wallet_adjustment_amount_cents))
        note
      end

      context "when fractional requests consume whole fee cents" do
        before do
          invoice.update!(coupons_amount_cents: 50, prepaid_credit_before_tax_amount_cents: 10,
            sub_total_excluding_taxes_amount_cents: 40, sub_total_including_taxes_amount_cents: 40,
            total_amount_cents: 40, total_paid_amount_cents: 40)
          fee1.update!(precise_coupons_amount_cents: 50, precise_wallet_coverage_before_tax_amount_cents: 10)
        end

        %w[24.51 25.49].each do |amount|
          it "reverses the original discounts for four requests of #{amount}" do
            notes = Array.new(4) { issue_estimated_credit(fee1, amount) }
            expect(notes.map { it.items.sole.precise_amount_cents }).to eq([amount.to_d] * 4)
            expect(notes.sum(&:coupons_adjustment_amount_cents)).to eq(50)
            expect(notes.sum(&:wallet_adjustment_amount_cents)).to eq(10)
            expect(notes.sum(&:total_amount_cents)).to eq(100 - 50 - 10)
          end
        end
      end

      context "when only one discounted fee uses the wallet" do
        let(:fee2) do
          create(:product_fee, invoice:, subscription: nil, amount_cents: 100, precise_amount_cents: 100,
            precise_coupons_amount_cents: 10, taxes_amount_cents: 0, taxes_rate: 0)
        end

        before do
          invoice.update!(fees_amount_cents: 200, coupons_amount_cents: 20, prepaid_credit_before_tax_amount_cents: 10,
            sub_total_excluding_taxes_amount_cents: 170, sub_total_including_taxes_amount_cents: 170,
            total_amount_cents: 170, total_paid_amount_cents: 170)
          fee1.update!(precise_coupons_amount_cents: 10, precise_wallet_coverage_before_tax_amount_cents: 10)
        end

        it "keeps the coupon and wallet totals when alternating fees" do
          notes = [[fee1, 1], [fee2, 5], [fee1, 99], [fee2, 95]].map { |fee, amount| issue_estimated_credit(fee, amount) }
          expect(notes.sum(&:coupons_adjustment_amount_cents)).to eq(10 + 10)
          expect(notes.sum(&:wallet_adjustment_amount_cents)).to eq(10)
          expect(notes.values_at(1, 3).map(&:wallet_adjustment_amount_cents)).to eq([0, 0])
          expect(notes.sum(&:total_amount_cents)).to eq(200 - 20 - 10)
        end
      end

      context "when a coupon and a wallet share a rounding cent" do
        before do
          invoice.update!(fees_amount_cents: 6000, coupons_amount_cents: 3000, prepaid_credit_before_tax_amount_cents: 1000,
            sub_total_excluding_taxes_amount_cents: 2000, sub_total_including_taxes_amount_cents: 2000,
            total_amount_cents: 2000, total_paid_amount_cents: 2000)
          fee1.update!(amount_cents: 6000, precise_amount_cents: 6000, precise_coupons_amount_cents: 3000,
            precise_wallet_coverage_before_tax_amount_cents: 1000)
        end

        it "keeps both discounts nonnegative and reconciles them across partial notes" do
          # The cumulative net rounds from 4000 / 3 to 4001 / 3, using the entire second cent.
          notes = [4000, 1, 1999].map { |amount| issue_estimated_credit(fee1, amount) }

          expect(notes.second).to have_attributes(coupons_adjustment_amount_cents: 0, wallet_adjustment_amount_cents: 0, total_amount_cents: 1)
          expect(notes.sum(&:coupons_adjustment_amount_cents)).to eq(3000)
          expect(notes.sum(&:wallet_adjustment_amount_cents)).to eq(1000)
          expect(notes.sum(&:total_amount_cents)).to eq(6000 - 3000 - 1000)
        end
      end

      context "when the remaining refund differs from the prorated gross" do
        before do
          invoice.update!(prepaid_credit_before_tax_amount_cents: 20, sub_total_excluding_taxes_amount_cents: 80,
            taxes_rate: 20, taxes_amount_cents: 16, sub_total_including_taxes_amount_cents: 96, total_amount_cents: 96, total_paid_amount_cents: 96)
          fee1.update!(precise_wallet_coverage_before_tax_amount_cents: 20, taxes_rate: 20, taxes_amount_cents: 16, taxes_precise_amount_cents: 16)
          create(:fee_applied_tax, fee: fee1, tax:, amount_cents: 16)
          create(:invoice_applied_tax, invoice:, tax:, amount_cents: 16)
        end

        [8, 92].each do |first|
          it "accepts the estimated refund after refunding #{first} gross cents" do
            [first, 100 - first].each do |amount|
              items = [{fee_id: fee1.id, amount_cents: amount}]
              estimate = CreditNotes::EstimateService.call!(invoice: invoice.reload, items:).credit_note
              # 8% of 80 net and 16 VAT rounds to 6 + 1. The other share gets the balance.
              expect(estimate.refund_amount_cents).to eq((amount == 8) ? 6 + 1 : 96 - 7)
              expect(described_class.call(invoice: invoice.reload, items:, refund_amount_cents: estimate.refund_amount_cents)).to be_success
            end
            expect(invoice.reload.credit_notes.sum(:refund_amount_cents)).to eq(80 + 16)
            expect(invoice.refundable_amount_cents).to eq(0)
          end
        end
      end

      context "when repeated credits split two VAT rates at half cents" do
        let(:fee2) { create(:product_fee, invoice:, subscription: nil) }

        before do
          invoice.update!(fees_amount_cents: 220, prepaid_credit_before_tax_amount_cents: 20,
            sub_total_excluding_taxes_amount_cents: 200, taxes_amount_cents: 20, sub_total_including_taxes_amount_cents: 220,
            total_amount_cents: 220, total_paid_amount_cents: 220)
          [[fee1, 5], [fee2, 15]].each do |fee, rate|
            tax = create(:tax, organization:, rate:)
            fee.update!(amount_cents: 110, precise_amount_cents: 110, precise_wallet_coverage_before_tax_amount_cents: 10,
              taxes_amount_cents: rate, taxes_precise_amount_cents: rate, taxes_rate: rate)
            create(:fee_applied_tax, fee:, tax:, amount_cents: rate, precise_amount_cents: rate)
            create(:invoice_applied_tax, invoice:, tax:, amount_cents: rate)
          end
        end

        [[11, 99], [99, 11], Array.new(10, 11)].each do |parts|
          it "settles each VAT rate independently when alternating fees in #{parts.size} parts starting with #{parts.first}" do
            # Each 11 gross cents credits 10 net, carrying half a cent of VAT at either rate.
            notes = parts.flat_map { |amount| [fee1, fee2].map { |fee| issue_estimated_credit(fee, amount) } }
            expect(notes.sum(&:total_amount_cents)).to eq(200 + 5 + 15)
            expect(notes.flat_map(&:applied_taxes).group_by(&:tax_rate).transform_values { it.sum(&:amount_cents) })
              .to eq(invoice.applied_taxes.pluck(:tax_rate, :amount_cents).to_h)
          end
        end

        it "never credits more than the invoice booked for either rate" do
          # Each tenth credits 10 net cents per fee, plus 0.5 and 1.5 cents of VAT.
          items = [fee1, fee2].map { |fee| {fee_id: fee.id, amount_cents: 11} }
          notes = Array.new(10) do
            described_class.call!(invoice: invoice.reload, items:, credit_amount_cents: 10 + 10 + 2).credit_note.reload
          end

          taxes = notes.flat_map(&:applied_taxes)
          expect(taxes.map(&:amount_cents)).to all(be >= 0)
          expect(taxes.group_by(&:tax_rate).transform_values { it.sum(&:amount_cents) })
            .to eq(invoice.applied_taxes.pluck(:tax_rate, :amount_cents).to_h)
        end
      end

      context "when a provider allocates the rounding cents to the first fee" do
        let(:fee2) { create(:product_fee, invoice:, subscription: nil) }

        before do
          invoice.update!(fees_amount_cents: 2 * 110, prepaid_credit_before_tax_amount_cents: 2 * 10,
            sub_total_excluding_taxes_amount_cents: 200, taxes_amount_cents: 2 * 5, sub_total_including_taxes_amount_cents: 210,
            total_amount_cents: 210, total_paid_amount_cents: 210)
          # Both jurisdictions charge 5 on 200 net and book 3 on the first fee and 2 on the second.
          codes = %w[state city]
          codes.each do |code|
            create(:invoice_applied_tax, invoice:, tax: nil, tax_code: code, tax_rate: 2.5,
              fees_amount_cents: 200, taxable_base_amount_cents: 200, amount_cents: 5)
          end
          [[fee1, 3], [fee2, 2]].each do |fee, booked|
            fee.update!(amount_cents: 110, precise_amount_cents: 110, precise_wallet_coverage_before_tax_amount_cents: 10,
              taxes_amount_cents: 2 * booked, taxes_precise_amount_cents: 5, taxes_rate: 5)
            codes.each do |code|
              create(:fee_applied_tax, fee:, tax: nil, tax_code: code, tax_rate: 2.5, amount_cents: booked, precise_amount_cents: "2.5")
            end
          end
        end

        it "refunds the recorded provider cents even when the second fee is credited first" do
          expect(issue_estimated_credit(fee2, 110).total_amount_cents).to eq(100 + 2 + 2)
          expect(issue_estimated_credit(fee1, 110).total_amount_cents).to eq(100 + 3 + 3)
        end
      end

      context "when native VAT is 100.5 cents on each of eight identical fees" do
        let(:vat) { create(:tax, organization:, rate: 10) }
        let(:fees) do
          Array.new(8) do |index|
            create(:product_fee, invoice:, subscription: nil, created_at: invoice.created_at + index.seconds,
              amount_cents: 1105, precise_amount_cents: 1105, precise_wallet_coverage_before_tax_amount_cents: 100)
          end
        end
        let(:other_fee) { create(:product_fee, invoice:, subscription: nil, amount_cents: 100, precise_amount_cents: 100) }

        before do
          # The wallet leaves 1005 taxable at 10% per fee. The unrelated fee adds 100 at 20%.
          (fees + [other_fee]).each do |fee|
            Fees::ApplyTaxesService.call!(fee:, tax_codes: [(fee == other_fee) ? tax.code : vat.code])
            fee.save!
          end
          invoice.reload.prepaid_credit_before_tax_amount_cents = 8 * 100
          Invoices::ComputeAmountsFromFees.call!(invoice:)
          invoice.update!(total_paid_amount_cents: invoice.total_amount_cents)
        end

        [:first, :last].each do |order|
          it "refunds the same VAT for the #{order} four fees and settles the remaining VAT" do
            groups = [fees.first(4), fees.last(4)]
            groups.reverse! if order == :last
            groups.each do |group|
              items = group.map { |fee| {fee_id: fee.id, amount_cents: fee.amount_cents} }
              estimate = CreditNotes::EstimateService.call!(invoice: invoice.reload, items:).credit_note
              # Four net fees of 1005 carry exactly 402 cents of VAT.
              refund = 4 * 1005 + 402
              expect(estimate.refund_amount_cents).to eq(refund)
              preview = described_class.call!(invoice: invoice.reload, items:, refund_amount_cents: refund, context: :preview).credit_note
              note = described_class.call!(invoice: invoice.reload, items:, refund_amount_cents: refund).credit_note.reload
              expect([estimate, preview, note]).to all(have_attributes(taxes_amount_cents: 402, total_amount_cents: refund))
              expect(note.applied_taxes.sole).to have_attributes(tax_code: vat.code, amount_cents: 402)
            end

            expect(issue_estimated_credit(other_fee, 100).total_amount_cents).to eq(100 + 20)
            expect(invoice.reload.creditable_amount_cents).to eq(0)
          end
        end
      end

      context "when the invoice rounds fractional taxes across rates" do
        let(:fee2) { create(:product_fee, invoice:, subscription: nil) }

        before do
          # 4 cents at 10% and 2 at 20% each book zero alone, but together book one cent.
          invoice.update!(fees_amount_cents: 8, prepaid_credit_before_tax_amount_cents: 2,
            sub_total_excluding_taxes_amount_cents: 6, taxes_amount_cents: 1, sub_total_including_taxes_amount_cents: 7,
            total_amount_cents: 7, total_paid_amount_cents: 7)
          [[fee1, 5, 10], [fee2, 3, 20]].each do |fee, gross, rate|
            tax = create(:tax, organization:, rate:)
            fee.update!(amount_cents: gross, precise_amount_cents: gross, precise_wallet_coverage_before_tax_amount_cents: 1,
              taxes_amount_cents: 0, taxes_precise_amount_cents: "0.4", taxes_rate: rate)
            create(:fee_applied_tax, fee:, tax:, amount_cents: 0, precise_amount_cents: "0.4")
            create(:invoice_applied_tax, invoice:, tax:, amount_cents: 0)
          end
        end

        it "credits the shared tax cent once across separate notes" do
          notes = [issue_estimated_credit(fee1, 5), issue_estimated_credit(fee2, 3)]
          expect(notes.sum(&:taxes_amount_cents)).to eq(1)
          expect(notes.sum(&:total_amount_cents)).to eq(4 + 2 + 1)
        end
      end

      context "when the wallet covers the first product fee in full" do
        let(:fee2) { create(:product_fee, invoice:, subscription: nil, amount_cents: 100, precise_amount_cents: 100, taxes_amount_cents: 20, taxes_rate: 20) }
        let(:items) { [fee1, fee2].map { |fee| {fee_id: fee.id, amount_cents: 100} } }
        let(:credit_amount_cents) { 100 + 20 }

        before do
          invoice.update!(fees_amount_cents: 100 + 100, prepaid_credit_before_tax_amount_cents: 100,
            sub_total_excluding_taxes_amount_cents: 100, taxes_amount_cents: 20,
            sub_total_including_taxes_amount_cents: 100 + 20, total_amount_cents: 100 + 20, total_paid_amount_cents: 100 + 20)
          fee1.update!(precise_wallet_coverage_before_tax_amount_cents: 100)
          create(:fee_applied_tax, fee: fee2, tax:, amount_cents: 20)
          create(:invoice_applied_tax, invoice:, tax:, amount_cents: 20)
        end

        it "estimates zero for the covered fee and credits only the other fee and its tax" do
          estimate = CreditNotes::EstimateService.call!(invoice:, items: [items.first]).credit_note
          expect(estimate.total_amount_cents).to eq(0)
          expect(result.credit_note.reload).to have_attributes(sub_total_excluding_taxes_amount_cents: 100,
            taxes_amount_cents: 20, total_amount_cents: 100 + 20)
        end
      end

      context "with partial credits after a before-tax payment" do
        before do
          invoice.update!(prepaid_credit_before_tax_amount_cents: 50, sub_total_excluding_taxes_amount_cents: 50,
            sub_total_including_taxes_amount_cents: 50, total_amount_cents: 50, total_paid_amount_cents: 50)
          fee1.update!(precise_wallet_coverage_before_tax_amount_cents: 50)
        end

        def credit_part(amount, fee: fee1)
          items = [{fee_id: fee.id, amount_cents: amount}]
          estimate = CreditNotes::EstimateService.call!(invoice: invoice.reload, items:).credit_note
          note = described_class.call!(invoice: invoice.reload, items:, credit_amount_cents: estimate.credit_amount_cents).credit_note
          expect(note.reload.total_amount_cents).to eq(estimate.total_amount_cents)
          note
        end

        it "rounds the cumulative remainder across four equal credits" do
          notes = Array.new(4) { credit_part(25) }

          # The cumulative halves of 25, 50, 75 and 100 round to 13, 25, 38 and 50.
          expect(notes.map(&:total_amount_cents)).to eq([13, 12, 13, 12])
          expect(notes.map { it.reload.sub_total_excluding_taxes_amount_cents }).to eq([13, 12, 13, 12])
          expect(notes.map(&:wallet_adjustment_amount_cents)).to eq([12, 13, 12, 13])
          expect(invoice.credit_notes.finalized.sum(:total_amount_cents)).to eq(100 - 50)
        end

        context "when reporting the notes to tax providers" do
          let(:anrok) { create(:anrok_integration, organization:) }
          let(:avalara) { create(:avalara_integration, organization:) }

          def reported_fees(integration, credit_note)
            Integrations::Aggregator::Taxes::CreditNotes::Payloads::Factory.new_instance(
              integration:, customer:, integration_customer: nil, credit_note:
            ).body.sole.fetch("fees")
          end

          it "reports each note's rounded subtotal to both providers" do
            notes = Array.new(4) { credit_part(25) }

            # Each quarter of the 50-cent balance is 12.5 cents before cumulative rounding.
            expect(notes.map { reported_fees(anrok, it).sole.fetch("amount_cents") }).to eq([-13, -12, -13, -12])
            expect(notes.map { reported_fees(avalara, it).sole.fetch("amount") }).to eq(%w[-0.13 -0.12 -0.13 -0.12])
          end

          context "when two fees each contribute half a cent" do
            let(:fee2) do
              create(:product_fee, invoice:, subscription: nil, amount_cents: 100, precise_amount_cents: 100,
                precise_wallet_coverage_before_tax_amount_cents: 50)
            end
            let(:items) { [fee1, fee2].map { |fee| {fee_id: fee.id, amount_cents: 25} } }
            let(:credit_amount_cents) { 25 } # 2 * (25 / 2)

            before do
              invoice.update!(fees_amount_cents: 200, prepaid_credit_before_tax_amount_cents: 100,
                sub_total_excluding_taxes_amount_cents: 100, sub_total_including_taxes_amount_cents: 100,
                total_amount_cents: 100, total_paid_amount_cents: 100)
            end

            it "allocates the rounding cent to only one line" do
              expect(reported_fees(anrok, result.credit_note).pluck("amount_cents")).to eq([-13, -12])
              expect(reported_fees(avalara, result.credit_note).pluck("amount")).to eq(%w[-0.13 -0.12])
            end
          end
        end

        it "keeps the first half-cent in the rounding history after voiding a note" do
          first = credit_part(25)
          CreditNotes::VoidService.call!(credit_note: first)

          expect(first.reload).to be_voided
          expect(first.total_amount_cents).to eq(13) # 25 / 2 rounded up
          expect(credit_part(25).total_amount_cents).to eq(25 - 13)
        end

        context "when three partial notes exhaust a fee with a half-cent of tax" do
          let(:tax) { create(:tax, organization:, rate: 10) }

          before do
            # The uncovered 25 cents carry 2.5 cents of tax, booked as 3 on the invoice.
            invoice.update!(fees_amount_cents: 75, sub_total_excluding_taxes_amount_cents: 75 - 50, taxes_amount_cents: 3,
              sub_total_including_taxes_amount_cents: 25 + 3, total_amount_cents: 25 + 3, total_paid_amount_cents: 25 + 3)
            fee1.update!(amount_cents: 75, precise_amount_cents: 75, taxes_rate: 10, taxes_amount_cents: 3, taxes_precise_amount_cents: "2.5")
            create(:fee_applied_tax, fee: fee1, tax:, amount_cents: 3)
            create(:invoice_applied_tax, invoice:, tax:, amount_cents: 3)
          end

          it "settles the booked VAT when a fractional request consumes the last whole fee cent" do
            note = credit_part("74.99")

            expect(note.taxes_amount_cents).to eq(3) # 10% of 25, rounded on the invoice
            expect(note.total_amount_cents).to eq(75 - 50 + 3)
            expect(fee1.reload.creditable_amount_cents).to eq(0)
            expect(invoice.reload.creditable_amount_cents).to eq(0)
          end

          it "credits the last cent of booked tax in the estimate, preview and issued note" do
            notes = Array.new(2) { credit_part(25) }
            # The first two notes credited 17 of the 25 uncovered cents and 2 of the 3 tax cents.
            preview = described_class.call!(invoice: invoice.reload, items: [{fee_id: fee1.id, amount_cents: 25}],
              credit_amount_cents: (25 - 17) + (3 - 2), context: :preview).credit_note
            expect(preview.taxes_amount_cents).to eq(1)
            notes << credit_part(25)

            expect(notes.map(&:taxes_amount_cents)).to eq([1, 1, 1])
            expect(notes.sum(&:total_amount_cents)).to eq(75 - 50 + 3)
            expect(notes.last.applied_taxes.sole.amount_cents).to eq(1)
          end

          context "when the invoice also has an untaxed fee" do
            let(:untaxed_fee) do
              create(:product_fee, invoice:, subscription: nil, amount_cents: 20, precise_amount_cents: 20,
                taxes_rate: 0, taxes_amount_cents: 0, taxes_precise_amount_cents: 0)
            end

            before do
              untaxed_fee
              invoice.update!(fees_amount_cents: 75 + 20, sub_total_excluding_taxes_amount_cents: 25 + 20,
                sub_total_including_taxes_amount_cents: 25 + 20 + 3, total_amount_cents: 25 + 20 + 3, total_paid_amount_cents: 25 + 20 + 3)
            end

            it "credits the last cent of tax before the untaxed fee is credited" do
              notes = Array.new(3) { credit_part(25) }
              notes << credit_part(20, fee: untaxed_fee)

              expect(notes.map(&:taxes_amount_cents)).to eq([1, 1, 1, 0])
              expect(notes.sum(&:total_amount_cents)).to eq(invoice.total_amount_cents)
            end

            it "credits the same tax when the untaxed fee is credited first" do
              notes = [credit_part(20, fee: untaxed_fee)]
              notes.concat(Array.new(3) { credit_part(25) })

              expect(notes.map(&:taxes_amount_cents)).to eq([0, 1, 1, 1])
              expect(notes.sum(&:total_amount_cents)).to eq(invoice.total_amount_cents)
            end
          end

          context "when an uncredited fee was fully covered by the wallet" do
            before do
              create(:product_fee, invoice:, subscription: nil, amount_cents: 100, precise_amount_cents: 100,
                precise_wallet_coverage_before_tax_amount_cents: 100)
              invoice.update!(fees_amount_cents: 75 + 100, prepaid_credit_before_tax_amount_cents: 50 + 100)
            end

            it "still includes the remaining tax when the last uncovered fee is credited" do
              notes = Array.new(3) { credit_part(25) }
              expect(notes.sum(&:total_amount_cents)).to eq(75 - 50 + 3)
            end
          end
        end

        it "uses only the remaining credit on the second half-cent tie" do
          expect(credit_part(51).total_amount_cents).to eq(26) # 51 / 2 rounded up
          expect(credit_part(49).total_amount_cents).to eq(50 - 26)
        end

        it "previews the next share without consuming it" do
          credit_part(25)
          preview = described_class.call!(invoice: invoice.reload, items: [{fee_id: fee1.id, amount_cents: 25}],
            credit_amount_cents: 25 - 13, context: :preview).credit_note

          expect(preview).not_to be_persisted
          expect(preview.total_amount_cents).to eq(25 - 13)
          expect(credit_part(25).total_amount_cents).to eq(preview.total_amount_cents)
        end

        it "refuses a manual credit above the net balance even by one cent" do
          credit_part(51)
          result = described_class.call(invoice: invoice.reload, items: [{fee_id: fee1.id, amount_cents: 49}], credit_amount_cents: 25)

          expect(result).not_to be_success
          expect(result.error.messages[:base]).to include("higher_than_remaining_invoice_amount")
          expect(invoice.credit_notes.finalized.sum(:total_amount_cents)).to eq(26)
        end

        it "keeps tax rounding separate and leaves the uncovered fee creditable" do
          other_fee = create(:fee, invoice:, amount_cents: 20, precise_amount_cents: 20, taxes_amount_cents: 0, taxes_rate: 0)
          invoice.update!(fees_amount_cents: 100 + 20, taxes_amount_cents: 10, sub_total_excluding_taxes_amount_cents: 50 + 20,
            sub_total_including_taxes_amount_cents: 50 + 20 + 10, total_amount_cents: 80, total_paid_amount_cents: 80)
          fee1.update!(taxes_rate: 20, taxes_amount_cents: 10, taxes_precise_amount_cents: 10)
          create(:fee_applied_tax, fee: fee1, tax:, amount_cents: 10)
          create(:invoice_applied_tax, invoice:, tax:, amount_cents: 10)

          notes = Array.new(4) { credit_part(25) }

          expect(notes.sum(&:taxes_amount_cents)).to eq(50 * 20 / 100)
          expect(notes.sum(&:total_amount_cents)).to eq(50 + 10)
          expect(credit_part(20, fee: other_fee).total_amount_cents).to eq(20)
        end
      end

      it "creates a partial credit without changing the source invoice" do
        expect(result).to be_success

        credit_note = result.credit_note
        expect(credit_note.items.sole).to have_attributes(fee: fee1, amount_cents: 50)
        expect(credit_note.invoice).to eq(invoice)
        expect(credit_note.fees.sole.subscription_id).to be_nil
        expect(invoice.reload).to have_attributes(status: "finalized", total_amount_cents: 100)
      end

      context "when the customer's billing entity and tax change after invoicing" do
        let(:source_tax) { create(:tax, organization:, code: "source-tax", rate: 20) }
        let(:invoice) do
          create(:invoice, organization:, customer:, billing_entity: source_billing_entity, currency: "EUR",
            fees_amount_cents: 100, coupons_amount_cents: 20, status: :finalized, total_amount_cents: 96,
            total_paid_amount_cents: 96, taxes_amount_cents: 16, payment_status: :succeeded, version_number: 3)
        end
        let(:credit_amount_cents) { 48 }
        let(:source_billing_entity) { create(:billing_entity, organization:) }
        let(:fee1) do
          create(:fee, invoice:, subscription: nil, fee_type: :product, amount_cents: 100, precise_amount_cents: 100,
            precise_coupons_amount_cents: 20, invoiceable: contract_rate_card.rate_card.product, contract:,
            contract_rate_card:, rate_card_rate:, taxes_amount_cents: 16, taxes_rate: 20, taxes_precise_amount_cents: 16)
        end

        before do
          create(:fee_applied_tax, tax: source_tax, fee: fee1, tax_code: source_tax.code, tax_rate: 20,
            amount_cents: 16, precise_amount_cents: 16)
          create(:invoice_applied_tax, tax: source_tax, invoice:, tax_code: source_tax.code, tax_rate: 20,
            fees_amount_cents: 80, amount_cents: 16)

          current_billing_entity = create(:billing_entity, organization:)
          create(:tax, :applied_to_billing_entity, organization:, code: "current-tax", rate: 5,
            billing_entity: current_billing_entity)
          customer.update!(billing_entity: current_billing_entity)
          source_tax.update!(code: "changed-tax", rate: 10)
        end

        it "reverses the invoice's tax and coupon snapshots across partial credits" do
          expect(invoice.applied_taxes.sole).to have_attributes(
            tax_code: "source-tax",
            tax_rate: 20,
            fees_amount_cents: 80,
            taxable_base_amount_cents: 0,
            amount_cents: 16
          )
          expect(fee1.applied_taxes.sole).to have_attributes(tax_code: "source-tax", tax_rate: 20, amount_cents: 16)

          first_result = create_service.call

          expect(first_result).to be_success
          first_credit_note = first_result.credit_note
          expect(first_credit_note.billing_entity).to eq(source_billing_entity)
          expect(first_credit_note.applied_taxes.sole).to have_attributes(
            tax_code: "source-tax",
            tax_rate: 20,
            base_amount_cents: 40,
            amount_cents: 8
          )
          expect(first_credit_note.coupons_adjustment_amount_cents).to eq(10)
          expect(first_credit_note.total_amount_cents).to eq(48)

          second_result = create_service.call

          expect(second_result).to be_success
          second_credit_note = second_result.credit_note
          expect(second_credit_note.billing_entity).to eq(source_billing_entity)
          expect(second_credit_note.applied_taxes.sole).to have_attributes(
            tax_code: "source-tax",
            tax_rate: 20,
            base_amount_cents: 40,
            amount_cents: 8
          )
          expect(second_credit_note.coupons_adjustment_amount_cents).to eq(10)
          expect(CreditNote.where(invoice:).sum(:taxes_amount_cents)).to eq(16)
          expect(CreditNote.where(invoice:).sum(:coupons_adjustment_amount_cents)).to eq(20)
          expect(CreditNote.where(invoice:).sum(:total_amount_cents)).to eq(96)
        end
      end

      context "when the fee belongs to another invoice" do
        let(:other_invoice) { create(:invoice, organization:, customer:, version_number: 3) }
        let(:fee1) do
          create(:fee, invoice: other_invoice, subscription: nil, fee_type: :product, amount_cents: 100, precise_amount_cents: 100,
            invoiceable: contract_rate_card.rate_card.product, contract:, contract_rate_card:, rate_card_rate:)
        end

        it "rejects the fee" do
          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::NotFoundFailure)
        end
      end
    end

    context "when invoice is v3 with coupons" do
      let(:invoice) do
        create(
          :invoice,
          organization:,
          customer:,
          currency: "EUR",
          fees_amount_cents: 20,
          coupons_amount_cents: 10,
          taxes_amount_cents: 2,
          total_amount_cents: 12,
          total_paid_amount_cents: 12,
          payment_status: :succeeded,
          taxes_rate: 20,
          version_number: 3
        )
      end

      let(:fee1) do
        create(:fee, invoice:, amount_cents: 10, taxes_amount_cents: 1, taxes_rate: 20, precise_coupons_amount_cents: 5)
      end

      let(:fee2) do
        create(:fee, invoice:, amount_cents: 10, taxes_amount_cents: 1, taxes_rate: 20, precise_coupons_amount_cents: 5)
      end

      let(:credit_amount_cents) { 6 }
      let(:refund_amount_cents) { 3 }
      let(:items) do
        [
          {
            fee_id: fee1.id,
            amount_cents: 10
          },
          {
            fee_id: fee2.id,
            amount_cents: 5
          }
        ]
      end

      it "takes coupons amount into account" do
        result = create_service.call

        expect(result).to be_success

        credit_note = result.credit_note
        expect(credit_note).to have_attributes(
          invoice:,
          customer: invoice.customer,
          currency: invoice.currency,
          credit_status: "available",
          refund_status: "pending",
          reason: "other",
          sub_total_excluding_taxes_amount_cents: 8,
          total_amount_cents: 10,
          credit_amount_cents: 7,
          refund_amount_cents: 3,
          balance_amount_cents: 7,
          coupons_adjustment_amount_cents: 8,
          taxes_amount_cents: 2,
          taxes_rate: 20
        )
        expect(credit_note.items.sum(:amount_cents)).to eq(credit_note.items.sum(:precise_amount_cents))
        expect(credit_note.applied_taxes.count).to eq(1)

        expect(credit_note.items.count).to eq(2)

        item1 = credit_note.items.order(created_at: :asc).first
        expect(item1).to have_attributes(
          fee: fee1,
          amount_cents: 10,
          amount_currency: invoice.currency,
          precise_amount_cents: 10
        )

        item2 = credit_note.items.order(created_at: :asc).last
        expect(item2).to have_attributes(
          fee: fee2,
          amount_cents: 5,
          amount_currency: invoice.currency
        )
      end
    end

    context "when invoice is credit", :premium do
      let(:invoice) do
        create(
          :invoice,
          :credit,
          organization:,
          customer:,
          currency: "EUR",
          fees_amount_cents: 1000,
          taxes_amount_cents: 200,
          total_amount_cents: 1200,
          total_paid_amount_cents: 1200,
          payment_status: :succeeded
        )
      end
      let(:wallet) { create(:wallet, customer:, balance_cents: 1200, rate_amount:, credits_balance: 1, traceable: false) }
      let(:rate_amount) { 10 }
      let(:wallet_transaction) { create(:wallet_transaction, wallet:) }
      let(:fee1) { create(:credit_fee, invoice:, invoiceable: wallet_transaction, amount_cents: 1000, taxes_rate: 20) }
      let(:fee2) { nil }
      let(:credit_amount_cents) { 0 }
      let(:refund_amount_cents) { 1200 }
      let(:items) do
        [
          {
            fee_id: fee1.id,
            amount_cents: 1000
          }
        ]
      end
      let(:automatic) { false }

      before do
        wallet
      end

      it "creates credit note and voids corresponding amount of credits from the wallet" do
        result = create_service.call

        expect(result).to be_success

        credit_note = result.credit_note
        expect(credit_note.refund_amount_cents).to eq(1200)
        wallet_transaction = wallet.wallet_transactions.order(:created_at).last
        # we're refunding 12_00 cents -> 12 euros, the rate of the wallet is 10, 1 credit = 10 euros, so credit amount in the transaction is 1.2, while the money amount is 12
        expect(wallet_transaction.credit_amount).to eq(1.2)
        expect(wallet_transaction.amount).to eq(12)
        expect(wallet_transaction.transaction_status).to eq("voided")
        expect(wallet_transaction.transaction_type).to eq("outbound")
        expect(wallet.reload.balance_cents).to eq(0)
      end

      context "with different rate amount" do
        let(:rate_amount) { 20 }

        it "calculates correct credits amount" do
          result = create_service.call

          expect(result).to be_success

          credit_note = result.credit_note
          expect(credit_note.refund_amount_cents).to eq(1200)
          wallet_transaction = wallet.wallet_transactions.order(:created_at).last
          expect(wallet_transaction.credit_amount).to eq(0.6)
          expect(wallet_transaction.amount).to eq(12)
        end
      end

      context "when wallet is traceable" do
        let(:wallet) do
          create(:wallet,
            customer:,
            balance_cents: 1500,
            rate_amount:,
            credits_balance: 1.5,
            traceable: true)
        end
        let(:wallet_transaction) do
          create(:wallet_transaction,
            wallet:,
            organization:,
            transaction_type: :inbound,
            transaction_status: :purchased,
            status: :settled,
            amount: 12,
            credit_amount: 1.2,
            remaining_amount_cents: 1200)
        end
        let!(:other_inbound_transaction) do
          create(:wallet_transaction,
            wallet:,
            organization:,
            transaction_type: :inbound,
            transaction_status: :granted,
            status: :settled,
            amount: 5,
            credit_amount: 0.5,
            remaining_amount_cents: 500,
            priority: 1)
        end

        it "consumes from the specific inbound transaction linked to the invoice" do
          result = create_service.call

          expect(result).to be_success

          outbound_transaction = wallet.wallet_transactions.outbound.order(:created_at).last
          expect(outbound_transaction).to be_present

          consumption = outbound_transaction.fundings.first
          expect(consumption.inbound_wallet_transaction).to eq(wallet_transaction)
          expect(consumption.consumed_amount_cents).to eq(1200)

          expect(wallet_transaction.reload.remaining_amount_cents).to eq(0)
          expect(other_inbound_transaction.reload.remaining_amount_cents).to eq(500)
        end
      end

      context "when wallet is terminated" do
        let(:wallet) { create :wallet, customer:, balance_cents: 1000, rate_amount:, status: :terminated }

        it "returns error" do
          result = create_service.call

          expect(result).not_to be_success

          expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
          expect(result.error.code).to eq("invalid_type_or_status")
        end
      end

      context "when associated wallet balance is less than requested sum" do
        let(:wallet) { create :wallet, customer:, balance_cents: 500, rate_amount: }

        it "returns error" do
          result = create_service.call

          expect(result).not_to be_success

          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages.keys).to include(:amount_cents)
        end
      end

      context "when creating credit_note with credit amount" do
        let(:credit_amount_cents) { 10 }

        it "returns error" do
          result = create_service.call

          expect(result).not_to be_success

          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages.keys).to include(:credit_amount_cents)
        end
      end
    end

    context "when invoice is voided" do
      let(:invoice) do
        create(
          :invoice,
          organization:,
          customer:,
          currency: "EUR",
          fees_amount_cents: 1000,
          total_amount_cents: 1000,
          total_paid_amount_cents: 1000,
          payment_status: :succeeded,
          status: :voided
        )
      end

      it "creates a credit note with finalized status instead of voided" do
        result = create_service.call
        expect(result).to be_success

        credit_note = result.credit_note
        expect(credit_note.invoice).to eq(invoice)
        expect(credit_note.status).to eq("finalized")
        expect(invoice.status).to eq("voided")
      end
    end

    context "when 'preview' context provided" do
      let(:context) { :preview }

      it "builds a credit note" do
        expect(result).to be_success

        credit_note = result.credit_note
        expect(credit_note).to be_a(CreditNote).and be_new_record
        expect(credit_note.invoice).to eq(invoice)
        expect(credit_note.customer).to eq(invoice.customer)
        expect(credit_note.issuing_date.to_s).to eq(Time.zone.today.to_s)

        expect(credit_note.coupons_adjustment_amount_cents).to eq(0)
        expect(credit_note.taxes_amount_cents).to eq(3)
        expect(credit_note.taxes_rate).to eq(20)
        expect(credit_note.applied_taxes.size).to eq(1)

        expect(credit_note.total_amount_currency).to eq(invoice.currency)
        expect(credit_note.total_amount_cents).to eq(18)

        expect(credit_note.credit_amount_currency).to eq(invoice.currency)
        expect(credit_note.credit_amount_cents).to eq(12)
        expect(credit_note.balance_amount_currency).to eq(invoice.currency)
        expect(credit_note.balance_amount_cents).to eq(12)
        expect(credit_note.credit_status).to eq("available")

        expect(credit_note.refund_amount_currency).to eq(invoice.currency)
        expect(credit_note.refund_amount_cents).to eq(6)
        expect(credit_note.refund_status).to eq("pending")

        expect(credit_note).to be_other

        expect(credit_note.items.size).to eq(2)
        expect(credit_note.items).to all be_new_record

        item1 = credit_note.items.first
        expect(item1.fee).to eq(fee1)
        expect(item1.amount_cents).to eq(10)
        expect(item1.amount_currency).to eq(invoice.currency)

        item2 = credit_note.items.second
        expect(item2.fee).to eq(fee2)
        expect(item2.amount_cents).to eq(5)
        expect(item2.amount_currency).to eq(invoice.currency)
      end

      it "does not persist any credit note" do
        expect { subject }.not_to change(CreditNote, :count)
      end

      it "does not persist any credit note item" do
        expect { subject }.not_to change(CreditNoteItem, :count)
      end

      it "does not call SegmentTrackJob" do
        expect { subject }.not_to have_enqueued_job(SegmentTrackJob)
      end

      it "does not deliver a webhook" do
        subject

        expect(SendWebhookJob).not_to have_been_enqueued.with("credit_note.created", CreditNote)
        expect(CreditNotes::GenerateDocumentsJob).not_to have_been_enqueued
      end

      it "does not send an email" do
        expect { subject }.not_to have_enqueued_job(SendEmailJob)
      end

      it "does not persist any metadata" do
        expect { subject }.not_to change(Metadata::ItemMetadata, :count)
      end

      context "with metadata" do
        let(:args) { {metadata: {"key1" => "value1"}} }

        it "does not persist metadata" do
          expect { subject }.not_to change(Metadata::ItemMetadata, :count)
        end

        it "builds metadata as new record" do
          result = create_service.call

          expect(result).to be_success
          expect(result.credit_note.metadata).to be_present
          expect(result.credit_note.metadata).to be_new_record
          expect(result.credit_note.metadata.value).to eq({"key1" => "value1"})
        end
      end
    end

    context "when total amount is zero" do
      let(:credit_amount_cents) { 0 }
      let(:refund_amount_cents) { 0 }
      let(:items) do
        [
          {
            fee_id: fee1.id,
            amount_cents: 0
          },
          {
            fee_id: fee2.id,
            amount_cents: 0
          }
        ]
      end

      it "returns a failure" do
        result = create_service.call

        expect(result).not_to be_success
        expect(CreditNote.count).to eq(0)

        expect(result.error.messages).to eq(base: ["total_amount_must_be_positive"])
      end
    end

    context "when reason is invalid" do
      let(:args) { {reason: "invalid"} }

      it "returns a failure" do
        result = create_service.call

        expect(result).not_to be_success
        expect(CreditNote.count).to eq(0)

        expect(result.error.messages).to eq(reason: ["value_is_invalid"])
      end
    end

    context "with refund only adjustements" do
      let(:tax) { create(:tax, organization:, rate: 25) }

      let(:invoice) do
        create(
          :invoice,
          total_amount_cents: 25000,
          taxes_amount_cents: 5000,
          fees_amount_cents: 20000,
          total_paid_amount_cents: 25000,
          taxes_rate: 25,
          payment_status: :succeeded
        )
      end

      let(:fee1) do
        create(
          :fee,
          invoice:,
          amount_cents: 20000,
          taxes_rate: 25
        )
      end

      let(:fee2) { nil }

      let(:items) do
        [
          {
            fee_id: fee1.id,
            amount_cents: 19333.33
          }
        ]
      end

      let(:refund_amount_cents) { 24166 }
      let(:credit_amount_cents) { 0 }

      it "estimates the credit note" do
        result = create_service.call

        expect(result).to be_success

        credit_note = result.credit_note
        expect(credit_note).to have_attributes(
          currency: invoice.currency,
          sub_total_excluding_taxes_amount_cents: 19333,
          credit_amount_cents: 0,
          refund_amount_cents: 24166,
          coupons_adjustment_amount_cents: 0,
          taxes_amount_cents: 4833,
          taxes_rate: 25
        )
      end
    end

    context "with offset_amount_cents" do
      let(:credit_amount_cents) { 0 }
      let(:refund_amount_cents) { 0 }
      let(:args) { {offset_amount_cents: 18} }

      it "creates credit note with offset amount and invoice settlement" do
        result = nil
        expect { result = create_service.call }.to change(InvoiceSettlement, :count).by(1)

        expect(result).to be_success
        expect(result.credit_note.offset_amount_cents).to eq(18)
        expect(result.credit_note.total_amount_cents).to eq(18)

        invoice_settlement = InvoiceSettlement.last
        expect(invoice_settlement.amount_cents).to eq(18)
        expect(invoice_settlement.settlement_type).to eq("credit_note")
        expect(invoice_settlement.target_invoice).to eq(invoice)
      end

      it "does not create invoice settlement when offset is zero" do
        create_service_with_args = described_class.new(
          invoice:, items:, reason: "other",
          credit_amount_cents: 10, refund_amount_cents: 0, offset_amount_cents: 0
        )
        expect { create_service_with_args.call }.not_to change(InvoiceSettlement, :count)
      end

      it "does not create invoice settlement in preview mode" do
        preview_service = described_class.new(
          invoice:, items:, reason: "other",
          credit_amount_cents: 0, refund_amount_cents: 0, offset_amount_cents: 18, context: :preview
        )
        expect { preview_service.call }.not_to change(InvoiceSettlement, :count)
      end
    end

    context "with credit invoices", :premium do
      let(:wallet) { create(:wallet, customer:, balance_cents: 1000) }
      let(:wallet_transaction) { create(:wallet_transaction, wallet:) }
      let(:fee1) { create(:credit_fee, invoice:, invoiceable: wallet_transaction, amount_cents: 1000, taxes_rate: 20) }
      let(:fee2) { nil }
      let(:items) { [{fee_id: fee1.id, amount_cents: 1000}] }
      let(:automatic) { false }

      before { wallet }

      context "when payment is pending" do
        let(:invoice) do
          create(:invoice, :credit, organization:, customer:, currency: "EUR",
            fees_amount_cents: 1000, taxes_amount_cents: 200, total_amount_cents: 1200, payment_status: :pending)
        end

        it "allows offset_amount_cents only" do
          service = described_class.new(
            invoice:, items: [{fee_id: fee1.id, amount_cents: 1000}],
            reason: "other",
            credit_amount_cents: 0, refund_amount_cents: 0, offset_amount_cents: 1200
          )
          result = service.call

          expect(result).to be_success
          expect(result.credit_note.offset_amount_cents).to eq(1200)
          expect(result.credit_note.credit_amount_cents).to eq(0)
          expect(result.credit_note.refund_amount_cents).to eq(0)
        end

        it "rejects credit_amount_cents" do
          service = described_class.new(
            invoice:, items:, reason: "other",
            credit_amount_cents: 500, refund_amount_cents: 0
          )
          result = service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
          expect(result.error.code).to eq("invalid_type_or_status")
        end

        it "rejects refund_amount_cents" do
          service = described_class.new(
            invoice:, items:, reason: "other",
            credit_amount_cents: 0, refund_amount_cents: 500
          )
          result = service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
          expect(result.error.code).to eq("invalid_type_or_status")
        end
      end

      context "when payment failed" do
        let(:invoice) do
          create(:invoice, :credit, organization:, customer:, currency: "EUR",
            fees_amount_cents: 1000, taxes_amount_cents: 200, total_amount_cents: 1200, payment_status: :failed)
        end

        it "allows offset_amount_cents only" do
          service = described_class.new(
            invoice:, items: [{fee_id: fee1.id, amount_cents: 1000}],
            reason: "other",
            credit_amount_cents: 0, refund_amount_cents: 0, offset_amount_cents: 1200
          )
          result = service.call

          expect(result).to be_success
          expect(result.credit_note.offset_amount_cents).to eq(1200)
          expect(result.credit_note.credit_amount_cents).to eq(0)
          expect(result.credit_note.refund_amount_cents).to eq(0)
        end

        it "rejects credit_amount_cents" do
          service = described_class.new(
            invoice:, items:, reason: "other",
            credit_amount_cents: 500, refund_amount_cents: 0
          )
          result = service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
          expect(result.error.code).to eq("invalid_type_or_status")
        end

        it "rejects refund_amount_cents" do
          service = described_class.new(
            invoice:, items:, reason: "other",
            credit_amount_cents: 0, refund_amount_cents: 500
          )
          result = service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
          expect(result.error.code).to eq("invalid_type_or_status")
        end
      end
    end
  end
end
