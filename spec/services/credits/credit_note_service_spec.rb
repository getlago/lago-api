# frozen_string_literal: true

require "rails_helper"

RSpec.describe Credits::CreditNoteService do
  subject(:credit_service) { described_class.new(invoice:, context:) }

  let(:invoice) do
    create(
      :invoice,
      customer:,
      currency: "EUR",
      total_amount_cents: amount_cents
    )
  end

  let(:amount_cents) { 100 }
  let(:subscription) { create(:subscription, customer:) }
  let(:subscription_fees) { [fee1, fee2] }
  let(:fee1) { create(:fee, invoice:, subscription:, amount_cents: 60, taxes_amount_cents: 0) }
  let(:fee2) { create(:charge_fee, invoice:, subscription:, amount_cents: 40, taxes_amount_cents: 0) }
  let(:customer) { create(:customer) }
  let(:context) { nil }

  let(:credit_note1) do
    create(
      :credit_note,
      total_amount_cents: 20,
      balance_amount_cents: 20,
      credit_amount_cents: 20,
      customer:
    )
  end

  let(:credit_note2) do
    create(
      :credit_note,
      total_amount_cents: 50,
      balance_amount_cents: 50,
      credit_amount_cents: 50,
      customer:
    )
  end

  before do
    credit_note1
    credit_note2
    subscription_fees
  end

  describe "concurrent invoice processing", transaction: false do
    let(:amount_cents) { 3100 }
    let(:credit_cents) { 1000 }
    let(:customer1) { create(:customer) }

    let(:invoice1) { create(:invoice, customer: customer1, total_amount_cents: amount_cents) }
    let(:invoice2) { create(:invoice, customer: customer1, total_amount_cents: amount_cents) }
    let(:invoice3) { create(:invoice, customer: customer1, total_amount_cents: amount_cents) }

    let(:credit_note1) { create(:credit_note, customer: customer1, balance_amount_cents: credit_cents) }
    let(:credit_note2) { create(:credit_note, customer: customer1, balance_amount_cents: credit_cents) }
    let(:credit_note3) { create(:credit_note, customer: customer1, balance_amount_cents: credit_cents) }

    before do
      credit_note1
      credit_note2
      credit_note3
    end

    it "applies credit notes correctly under concurrent access" do
      threads = [invoice1, invoice2, invoice3].map do |invoice|
        Thread.new do
          described_class.call(invoice:)
        end
      end

      threads.each(&:join)

      expect(credit_note1.reload.balance_amount_cents).to eq(0)
      expect(credit_note2.reload.balance_amount_cents).to eq(0)
      expect(credit_note3.reload.balance_amount_cents).to eq(0)
      expect(
        invoice1.credits.sum(:amount_cents) + invoice2.credits.sum(:amount_cents) + invoice3.credits.sum(:amount_cents)
      ).to eq(credit_cents * 3)
    end
  end

  describe ".call" do
    it "applies both credits without loading their original invoices or items" do
      queries = capture_sql { expect(credit_service.call).to be_success }

      expect(invoice.credit_notes_amount_cents).to eq(20 + 50)
      expect(queries.grep(/SELECT "(?:invoices|credit_note_items)"\./)).to be_empty
    end

    it "creates a list of credits" do
      result = credit_service.call

      expect(result).to be_success
      expect(result.credits.count).to eq(2)

      credit1 = result.credits.first
      expect(credit1.invoice).to eq(invoice)
      expect(credit1.credit_note).to eq(credit_note1)
      expect(credit1.amount_cents).to eq(20)
      expect(credit1.amount_currency).to eq("EUR")
      expect(credit1.before_taxes).to eq(false)
      expect(credit_note1.reload.balance_amount_cents).to be_zero
      expect(credit_note1).to be_consumed

      credit2 = result.credits.last
      expect(credit2.invoice).to eq(invoice)
      expect(credit2.credit_note).to eq(credit_note2)
      expect(credit2.amount_cents).to eq(50)
      expect(credit2.amount_currency).to eq("EUR")
      expect(credit2.before_taxes).to eq(false)
      expect(credit_note2.reload.balance_amount_cents).to be_zero
      expect(credit_note1).to be_consumed

      expect(invoice.credit_notes_amount_cents).to eq(70)

      expect(fee1.reload.precise_credit_notes_amount_cents).to eq(42)
      expect(fee2.reload.precise_credit_notes_amount_cents).to eq(28)
    end

    context "with before-tax wallet coverage" do
      let(:amount_cents) { (60 - 20) + 40 } # fee1 less wallet credit, plus fee2
      let(:fee1) { create(:fee, invoice:, subscription:, amount_cents: 60, taxes_amount_cents: 0, precise_wallet_coverage_before_tax_amount_cents: 20) }

      it "splits the two credits by what the fees still owe" do
        expect(credit_service.call).to be_success
        # Each fee owes 40. The first credit pays 20 * 40/80 = 10, the second pays 50 * (40 - 10)/(80 - 20) = 25.
        expect(fee1.reload.precise_credit_notes_amount_cents).to eq(10 + 25)
        expect(fee2.reload.precise_credit_notes_amount_cents).to eq(10 + 25)
      end
    end

    context "with taxes and coupons on the fees" do
      let(:amount_cents) { 90 } # 12 + 30 + 48, what the three fees owe
      let(:credit_note2) { nil }
      let(:subscription_fees) { [fee1, fee2, fee3] }
      let(:fee1) { create(:fee, invoice:, subscription:, amount_cents: 10, taxes_amount_cents: 2) }
      let(:fee2) { create(:charge_fee, invoice:, subscription:, amount_cents: 35, precise_coupons_amount_cents: 10, taxes_amount_cents: 5) }
      let(:fee3) { create(:charge_fee, invoice:, subscription:, amount_cents: 40, taxes_amount_cents: 8) }

      # Each share is rounded to 5 decimals alone: they add up to 20.00001 for a credit of 20, and no fee takes the difference.
      it "splits the credit by what each fee owes, coupons deducted and taxes included" do
        expect(credit_service.call.credits.sole.amount_cents).to eq(20)
        expect(fee1.reload.precise_credit_notes_amount_cents).to eq(BigDecimal("2.66667")) # 20 * 12 / 90
        expect(fee2.reload.precise_credit_notes_amount_cents).to eq(BigDecimal("6.66667")) # 20 * (35 - 10 + 5) / 90
        expect(fee3.reload.precise_credit_notes_amount_cents).to eq(BigDecimal("10.66667")) # 20 * 48 / 90
      end
    end

    context "when the fee taxes add up to one cent more than the invoice tax" do
      let(:amount_cents) { 444 } # 370 + 74 tax, while the fees owe 333.5 + 111.5 = 445
      let(:fee1) { create(:fee, invoice:, subscription:, amount_cents: 300, precise_coupons_amount_cents: 22.5, taxes_amount_cents: 56) }
      let(:fee2) { create(:charge_fee, invoice:, subscription:, amount_cents: 100, precise_coupons_amount_cents: 7.5, taxes_amount_cents: 19) }
      let(:credit_note1) { create(:credit_note, customer:, total_amount_cents: 100, credit_amount_cents: 100, balance_amount_cents: 100) }
      let(:credit_note2) { create(:credit_note, customer:, total_amount_cents: 500, credit_amount_cents: 500, balance_amount_cents: 500) }

      # Current behaviour: fee taxes are rounded one by one (56 + 19 = 75) and invoice tax once (74), so the shares
      # add up to 445 for credits of 444.
      it "covers each fee in full with the last credit note" do
        result = credit_service.call

        expect(result.credits.map { |credit| [credit.credit_note, credit.amount_cents] })
          .to eq([[credit_note1, 100], [credit_note2, 344]]) # 444 - 100, less than the balance of 500
        expect(fee1.reload.precise_credit_notes_amount_cents).to eq(BigDecimal("333.5")) # 300 - 22.5 + 56
        expect(fee2.reload.precise_credit_notes_amount_cents).to eq(BigDecimal("111.5")) # 100 - 7.5 + 19
        expect(credit_note2.reload.balance_amount_cents).to eq(156) # 500 - 344
      end

      context "when the last credit note is smaller than what is left" do
        let(:credit_note2) { create(:credit_note, customer:, total_amount_cents: 200, credit_amount_cents: 200, balance_amount_cents: 200) }

        # Current behaviour: the fees owe 445 for an invoice of 444, so the shares add up to 300.67568 for credits of 300.
        it "splits each credit note by what the previous one leaves on each fee" do
          result = credit_service.call

          expect(result.credits.map { |credit| [credit.credit_note, credit.amount_cents] })
            .to eq([[credit_note1, 100], [credit_note2, 200]])
          # First credit: 100 * 333.5 / 444 = 75.11261, then 75.11261 + 200 * (333.5 - 75.11261) / (444 - 100)
          expect(fee1.reload.precise_credit_notes_amount_cents).to eq(BigDecimal("225.33784"))
          # First credit: 100 * 111.5 / 444 = 25.11261, then 25.11261 + 200 * (111.5 - 25.11261) / (444 - 100)
          expect(fee2.reload.precise_credit_notes_amount_cents).to eq(BigDecimal("75.33784"))
          expect(credit_note2.reload.balance_amount_cents).to eq(0) # 200 - 200
        end
      end
    end

    it "creates credits in the database" do
      expect { credit_service.call }.to change(Credit, :count).by(2)
    end

    context "when preview mode" do
      let(:context) { :preview }

      it "does not create credits in the database" do
        expect { credit_service.call }.not_to change(Credit, :count)
      end
    end

    context "when invoice amount is 0" do
      let(:amount_cents) { 0 }

      it "does not create a credit" do
        result = credit_service.call

        expect(result).to be_success
        expect(result.credits.count).to eq(0)
      end
    end

    context "when credit notes have a different currency than the invoice" do
      let(:credit_note_usd) do
        create(
          :credit_note,
          total_amount_cents: 30,
          total_amount_currency: "USD",
          balance_amount_cents: 30,
          balance_amount_currency: "USD",
          credit_amount_cents: 30,
          credit_amount_currency: "USD",
          customer:
        )
      end

      before { credit_note_usd }

      it "only applies credit notes matching the invoice currency" do
        result = credit_service.call

        expect(result).to be_success
        expect(result.credits.count).to eq(2)
        expect(result.credits.map(&:credit_note)).to match_array([credit_note1, credit_note2])
        expect(credit_note_usd.reload.balance_amount_cents).to eq(30)
      end
    end

    context "when credit notes have contract provenance" do
      let(:contract) { create(:contract, customer:) }
      let(:contract_rate_card) { create(:contract_rate_card, organization: customer.organization, contract:) }
      let(:source_invoice) do
        create(:invoice, customer:, billing_entity: customer.billing_entity, total_amount_cents: 100)
      end
      let(:source_fee) { create(:product_fee, invoice: source_invoice) }
      let(:contract_credit_note) do
        create(
          :credit_note,
          invoice: source_invoice,
          customer:,
          total_amount_cents: 15,
          credit_amount_cents: 15,
          balance_amount_cents: 15
        )
      end

      before do
        create(:credit_note_item, credit_note: contract_credit_note, fee: source_fee)
        create(
          :credit_note_item,
          credit_note: contract_credit_note,
          fee: create(:fee, invoice: source_invoice, subscription:, fee_type: :subscription)
        )
      end

      it "applies a mixed-provenance note to an invoice from the same billing entity" do
        result = credit_service.call

        expect(result.credits.map(&:credit_note)).to include(contract_credit_note)
        expect(contract_credit_note.reload.balance_amount_cents).to eq(0)
      end

      context "when the target invoice has a different billing entity" do
        let(:invoice) do
          create(
            :invoice,
            customer:,
            billing_entity: create(:billing_entity, organization: customer.organization),
            currency: "EUR",
            total_amount_cents: amount_cents
          )
        end

        it "does not apply the note" do
          result = credit_service.call

          expect(result.credits.map(&:credit_note)).not_to include(contract_credit_note)
          expect(contract_credit_note.reload.balance_amount_cents).to eq(15)
        end

        context "when the credited fee is not a product fee" do
          let(:source_fee) do
            create(
              :fee,
              invoice: source_invoice,
              subscription:,
              fee_type: :subscription,
              contract_id: contract.id,
              contract_rate_card_id: contract_rate_card.id
            )
          end

          it "does not apply the note" do
            result = credit_service.call

            expect(result.credits.map(&:credit_note)).not_to include(contract_credit_note)
            expect(contract_credit_note.reload.balance_amount_cents).to eq(15)
          end
        end

        context "when the credited product fee has been discarded" do
          let(:source_fee) do
            create(
              :product_fee,
              invoice: source_invoice,
              contract_id: contract.id,
              contract_rate_card_id: contract_rate_card.id
            )
          end

          before { source_fee.discard }

          it "does not apply the note" do
            result = credit_service.call

            expect(result.credits.map(&:credit_note)).not_to include(contract_credit_note)
            expect(contract_credit_note.reload.balance_amount_cents).to eq(15)
          end
        end
      end

      context "when the credit note is subscription-only" do
        let(:source_fee) { create(:fee, invoice: source_invoice, subscription:, fee_type: :subscription) }
        let(:uncredited_product_fee) { create(:product_fee, invoice: source_invoice) }

        let(:invoice) do
          create(
            :invoice,
            customer:,
            billing_entity: create(:billing_entity, organization: customer.organization),
            currency: "EUR",
            total_amount_cents: amount_cents
          )
        end

        before { uncredited_product_fee }

        it "retains cross-entity application" do
          result = credit_service.call

          credit = result.credits.find { |applied_credit| applied_credit.credit_note == contract_credit_note }

          expect(credit).to be_present
          expect(credit.amount_cents).to eq(15)
          expect(contract_credit_note.reload.balance_amount_cents).to eq(0)
        end
      end

      context "when the source invoice is the target invoice" do
        let(:source_invoice) { invoice }

        it "does not apply the note back to its own invoice" do
          result = credit_service.call

          expect(result.credits.map(&:credit_note)).not_to include(contract_credit_note)
          expect(contract_credit_note.reload.balance_amount_cents).to eq(15)
        end
      end
    end

    context "when credit amount is higher than invoice amount" do
      let(:amount_cents) { 10 }

      it "creates a credit with partial credit note amount" do
        result = credit_service.call

        expect(result).to be_success
        expect(result.credits.count).to eq(1)

        credit = result.credits.first
        expect(credit.invoice).to eq(invoice)
        expect(credit.credit_note).to eq(credit_note1)
        expect(credit.amount_cents).to eq(10)
        expect(credit.amount_currency).to eq("EUR")
        expect(credit_note1.reload.balance_amount_cents).to eq(10)
        expect(credit_note1).to be_available
      end
    end
  end
end
