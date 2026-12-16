# frozen_string_literal: true

require "rails_helper"

describe CatalogWallets::SpendingRules::StageAmount do
  subject(:amounts) { described_class.call(inputs, tax_application:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let_it_be(:contract) { create(:contract, organization:, customer:) }
  let_it_be(:product) { create(:product, organization:) }
  let_it_be(:cards) do
    %w[api_calls data_exports storage support].index_with do |code|
      create(:contract_rate_card, organization:, contract:, rate_card: create(:rate_card, organization:, product:, code:))
    end
  end
  let_it_be(:rates) { cards.transform_values { |card| create(:rate_card_rate, organization:, rate_card: card.rate_card) } }

  let(:march_start) { Time.zone.parse("2026-03-01T00:00:00Z") }
  let(:tax_application) { "tax_on_consumption" }
  let(:invoice_total) { 1_000_000 }
  let(:invoice_taxes) { 0 }
  let(:invoice_credit_notes) { 0 }
  let(:invoice) do
    create(:invoice, organization:, customer:, total_amount_cents: invoice_total, taxes_amount_cents: invoice_taxes,
      credit_notes_amount_cents: invoice_credit_notes)
  end
  let(:rows) do
    {
      "Support" => {code: "support", amount: 90, tax: 18},
      "Data exports" => {code: "data_exports", amount: 100}
    }
  end
  let(:input_order) { rows.keys }

  let(:fees) do
    rows.to_h do |label, row|
      fee_invoice = row.fetch(:invoice) { invoice }
      fee = public_send(
        (fee_invoice && row.fetch(:saved, true)) ? :create : :build,
        :fee,
        organization:,
        invoice: fee_invoice,
        subscription: nil,
        fee_type: :product,
        invoiceable: product,
        contract:,
        contract_rate_card: cards.fetch(row[:code]),
        rate_card_rate: rates.fetch(row[:code]),
        amount_cents: row[:amount],
        precise_amount_cents: row[:amount],
        taxes_amount_cents: row.fetch(:tax, 0),
        taxes_precise_amount_cents: row.fetch(:exact_tax, row.fetch(:tax, 0)),
        precise_wallet_coverage_before_tax_amount_cents: row.fetch(:coverage, 0),
        precise_credit_notes_amount_cents: row.fetch(:credit_notes, 0),
        properties: {"from_datetime" => march_start.iso8601}
      )
      [label, fee]
    end
  end
  let(:labels) { fees.each_with_object({}.compare_by_identity) { |(label, fee), map| map[fee] = label } }
  let(:inputs) do
    input_order.map do |label|
      CatalogWallets::SpendingRules::FeeInput.new(
        fee: fees.fetch(label),
        window_started_at: march_start,
        ranking_amount: BigDecimal("0")
      )
    end
  end

  def labelled_amounts
    amounts.map { |input, cents| [labels.fetch(input.fee), cents] }
  end

  context "with before-tax coverage and a credit note" do
    let(:invoice_credit_notes) { 30 }
    let(:rows) do
      {
        "Support" => {code: "support", amount: 90, coverage: 70},
        "Data exports" => {code: "data_exports", amount: 100}
      }
    end

    it "spreads the credit only over the remaining 20 and 100 cents" do
      # The 30-cent credit is split over 100 for Data exports and 90 - 70 = 20 for Support.
      expect(labelled_amounts).to eq([
        ["Data exports", 100 - 30 * 100 / 120],
        ["Support", 20 - 30 * 20 / 120]
      ])
    end
  end

  context "with the before-tax stage" do
    let(:tax_application) { "tax_on_purchase" }
    let(:invoice_taxes) { 18 }

    it "ranks and pays each fee before tax" do
      expect(labelled_amounts).to eq([["Data exports", 100], ["Support", 90]])
    end

    context "with a credited fee" do
      let(:invoice_taxes) { 20 }
      let(:rows) do
        {
          "Support" => {code: "support", amount: 100, tax: 20, credit_notes: 30},
          "Data exports" => {code: "data_exports", amount: 50}
        }
      end

      it "ignores its tax and credit notes" do
        expect(labelled_amounts).to eq([["Support", 100], ["Data exports", 50]])
      end
    end
  end

  context "with the after-tax stage" do
    let(:invoice_taxes) { 18 }

    it "ranks and pays each fee with its tax" do
      expect(labelled_amounts).to eq([["Support", 90 + 18], ["Data exports", 100]])
    end
  end

  context "with an invoice whose tax was rounded once" do
    let(:invoice_taxes) { 1 }
    let(:rows) do
      {
        "Support" => {code: "support", amount: 100, tax: 1, exact_tax: BigDecimal("0.7"), credit_notes: 10},
        "Data exports" => {code: "data_exports", amount: 100, tax: 1, exact_tax: BigDecimal("0.6")}
      }
    end

    before { allow(invoice).to receive(:booked_tax_by_fee).and_call_original }

    it "adds the tax the invoice booked for each fee, less its credit notes" do
      expect(labelled_amounts).to eq(
        [
          ["Data exports", 100 + 0 - 0], # the invoice's 1 cent of tax went to Support, the larger exact tax
          ["Support", 100 + 1 - 10]
        ]
      )
    end

    it "reads the invoice's booked tax once" do
      amounts

      expect(invoice).to have_received(:booked_tax_by_fee).once
    end
  end

  context "with a fee built on a saved invoice that has not booked it" do
    let(:rows) { {"Support" => {code: "support", amount: 100, tax: 20, saved: false}} }

    it "adds the fee's own tax" do
      expect(labelled_amounts).to eq([["Support", 100 + 20]])
    end

    context "with a credit note on the invoice" do
      let(:invoice_credit_notes) { 10 }
      let(:rows) { {"Support" => {code: "support", amount: 100, tax: 20, credit_notes: 10, saved: false}} }

      it "keeps the fee's own credit note share" do
        expect(labelled_amounts).to eq([["Support", 100 + 20 - 10]])
      end
    end
  end

  context "with fees of the open window" do
    let(:rows) do
      {
        "Support" => {code: "support", amount: 100, tax: 20, invoice: nil},
        "Storage" => {code: "storage", amount: 150, credit_notes: 10, invoice: nil}
      }
    end

    it "adds each fee's own tax, less its credit notes" do
      expect(labelled_amounts).to eq([["Storage", 150 + 0 - 10], ["Support", 100 + 20]])
    end

    it "keeps the fees unsaved" do
      amounts

      expect(fees.values).to all(be_new_record)
    end

    context "with a fractional credit note" do
      let(:rows) do
        %w[api_calls data_exports support].to_h do |code|
          [code.humanize.sub("Api", "API"), {code:, amount: 1_000, credit_notes: BigDecimal("333.33333"), invoice: nil}]
        end
      end

      it "rounds on the running total of the open window's fees" do
        expect(labelled_amounts).to eq(
          [
            ["API calls", 667], # 666.66667 rounded
            ["Data exports", 666], # 1,333.33334 rounded, less 667
            ["Support", 667] # 2,000.00001 rounded, less 1,333
          ]
        )
      end
    end

    context "with a fee on an invoice" do
      let(:rows) do
        {
          "Support" => {code: "support", amount: 101, credit_notes: BigDecimal("0.5")},
          "Storage" => {code: "storage", amount: 101, credit_notes: BigDecimal("0.5"), invoice: nil}
        }
      end

      it "rounds the invoice's fees and the open window's fees on separate running totals" do
        expect(labelled_amounts).to eq([["Storage", 101], ["Support", 101]]) # 100.5 rounded half up in each group, not 101 then 100
      end
    end
  end

  context "with a fee whose amount rounds to zero" do
    let(:rows) do
      {
        "Support" => {code: "support", amount: 100, credit_notes: BigDecimal("99.6"), invoice: nil},
        "Data exports" => {code: "data_exports", amount: 100, invoice: nil}
      }
    end

    it "leaves the fee out" do
      expect(labelled_amounts).to eq([["Data exports", 100]]) # Support's 100 - 99.6 = 0.4 rounds to 0
    end
  end

  context "with a fee fully credited" do
    let(:rows) do
      {
        "Support" => {code: "support", amount: 100, tax: 20, credit_notes: 120},
        "Data exports" => {code: "data_exports", amount: 50}
      }
    end

    it "leaves the fee out" do
      expect(labelled_amounts).to eq([["Data exports", 50]])
    end
  end

  context "with a fee credited beyond its amount" do
    let(:invoice_taxes) { 20 }
    let(:rows) do
      {
        "Support" => {code: "support", amount: 100, tax: 20, credit_notes: BigDecimal("120.4")},
        "Data exports" => {code: "data_exports", amount: 61, credit_notes: BigDecimal("0.5")}
      }
    end

    it "pays nothing of it without changing the next fee's rounding" do
      # Support's 100 + 20 - 120.4 = -0.4 ranks last; Data exports' 61 - 0.5 = 60.5 rounds to 61
      expect(labelled_amounts).to eq([["Data exports", 61]])
    end
  end

  context "with a credit note spread over three fees" do
    let(:invoice_total) { 2_000 }
    let(:rows) do
      {
        "API calls" => {code: "api_calls", amount: 1_000, credit_notes: BigDecimal("333.33333")},
        "Data exports" => {code: "data_exports", amount: 1_000, credit_notes: BigDecimal("333.33333")},
        "Support" => {code: "support", amount: 1_000, credit_notes: BigDecimal("333.33333")}
      }
    end
    let(:expected_amounts) do
      [
        ["API calls", 667], # 666.66667 rounded
        ["Data exports", 666], # 1,333.33334 rounded, less 667
        ["Support", 667] # 2,000.00001 rounded, less 1,333
      ]
    end

    it "rounds on the running total of the invoice's fees" do
      expect(labelled_amounts).to eq(expected_amounts)
    end

    it "pays the invoice total" do
      expect(amounts.values.sum).to eq(2_000)
    end

    it "ranks each fee by its unrounded amount" do
      expect(amounts.keys.map(&:ranking_amount)).to all(be_a(BigDecimal).and(eq(BigDecimal("1000") - BigDecimal("333.33333"))))
    end

    context "with the fees given in another order" do
      let(:input_order) { ["Support", "API calls", "Data exports"] }

      it "gives the same order and amounts" do
        expect(labelled_amounts).to eq(expected_amounts)
      end
    end
  end

  context "with a credit note spread over each fee's own rounded tax" do
    let(:invoice_total) { (2 * 1_003) + 401 }
    let(:invoice_taxes) { 401 } # 20% of 2,006, rounded once, while each fee's own tax rounds to 201
    let(:invoice_credit_notes) { 2_000 }
    let(:rows) do
      # As Credits::CreditNoteService spreads it: 2,000 over each fee with its own tax, divided by the invoice's 2,407
      share = BigDecimal(2_000 * (1_003 + 201)) / 2_407
      {
        "Support" => {code: "support", amount: 1_003, tax: 201, exact_tax: BigDecimal("200.65"), credit_notes: share},
        "Data exports" => {code: "data_exports", amount: 1_003, tax: 201, exact_tax: BigDecimal("200.55"), credit_notes: share}
      }
    end

    it "scales the shares to the invoice's credit notes, so the fees owe what the invoice does" do
      # Each fee: its amount, plus the part of the invoice's 401 booked for it, less half of the 2,000 credited
      expect(labelled_amounts).to eq([["Support", 1_003 + 201 - 1_000], ["Data exports", 1_003 + 200 - 1_000]])
    end
  end

  context "with a credit note that leaves a fee half a cent" do
    let(:invoice_total) { (2 * 1_002) + 401 }
    let(:invoice_taxes) { 401 } # 20% of 2,004, rounded once, while each fee's own tax rounds to 200
    let(:invoice_credit_notes) { 2_001 }
    let(:rows) do
      # As Credits::CreditNoteService spreads it: 2,001 over each fee with its own tax, divided by the invoice's 2,405
      share = BigDecimal(2_001 * (1_002 + 200)) / 2_405
      {
        "Support" => {code: "support", amount: 1_002, tax: 200, exact_tax: BigDecimal("200.45"), credit_notes: share},
        "Data exports" => {code: "data_exports", amount: 1_002, tax: 200, exact_tax: BigDecimal("200.35"), credit_notes: share}
      }
    end

    it "keeps the half cent exact, so the first fee rounds it up" do
      # Support owes 1,002 + 201 - 1,000.5 = 202.5 and Data exports 1,002 + 200 - 1,000.5 = 201.5, on a running total of 404
      expect(labelled_amounts).to eq([["Support", 203], ["Data exports", 201]])
    end
  end

  context "with a credit note over fees of different amounts" do
    let(:invoice_total) { 1_002 + 2_002 + 601 }
    let(:invoice_taxes) { 601 } # 20% of 3,004, rounded once, while the fees' own taxes round to 200 and 400
    let(:invoice_credit_notes) { 901 }
    let(:rows) do
      # As Credits::CreditNoteService spreads it: 901 over each fee with its own tax, divided by the invoice's 3,605
      {
        "Support" => {code: "support", amount: 1_002, tax: 200, exact_tax: BigDecimal("200.4"),
                      credit_notes: BigDecimal(901 * (1_002 + 200)) / 3_605},
        "Data exports" => {code: "data_exports", amount: 2_002, tax: 400, exact_tax: BigDecimal("400.4"),
                           credit_notes: BigDecimal(901 * (2_002 + 400)) / 3_605}
      }
    end

    it "spreads the invoice's credit by each fee's amount after tax, so a half cent stays exact" do
      # 901 over amounts after tax of 1,202 and 2,402 gives 300.5 and 600.5: Data exports owes 2,002 + 401 - 600.5 = 1,802.5
      # and Support 1,002 + 200 - 300.5 = 901.5, on a running total of 2,704
      expect(labelled_amounts).to eq([["Data exports", 1_803], ["Support", 901]])
    end
  end

  context "with a credit note over fees taxed at different rates" do
    let(:invoice_total) { 1_000 + 1_000 + 200 }
    let(:invoice_taxes) { 200 }
    let(:invoice_credit_notes) { 600 }
    let(:rows) do
      {
        "Support" => {code: "support", amount: 1_000, credit_notes: BigDecimal("272.72727")},
        "Data exports" => {code: "data_exports", amount: 1_000, tax: 200, credit_notes: BigDecimal("327.27273")}
      }
    end

    it "spreads the invoice's credit by each fee's amount with its tax" do
      # 600 over 1,000 and 1,200: Data exports owes 1,200 - 327.27 = 872.73 and Support 1,000 - 272.73 = 727.27
      expect(labelled_amounts).to eq([["Data exports", 873], ["Support", 727]])
    end
  end

  context "with a credited fee left out of the inputs" do
    let(:invoice_credit_notes) { 500 }
    let(:rows) do
      {
        "Support" => {code: "support", amount: 1_000, credit_notes: 101},
        "Data exports" => {code: "data_exports", amount: 3_000, credit_notes: 303},
        "Storage" => {code: "storage", amount: 1_000, credit_notes: 101}
      }
    end
    let(:input_order) { ["Support", "Data exports"] }

    it "spreads the invoice's credit over every fee of the invoice" do
      # 500 over the 5,000 of all three fees after tax: 300 for Data exports and 100 for Support
      expect(labelled_amounts).to eq([["Data exports", 3_000 - 300], ["Support", 1_000 - 100]])
    end
  end

  context "with a credit on an invoice whose fees owe nothing" do
    let(:invoice_credit_notes) { 10 }
    let(:rows) { {"Support" => {code: "support", amount: 0}} }

    it "leaves the fee out" do
      expect(labelled_amounts).to eq([])
    end
  end

  context "with an invoice total below its fees" do
    let(:invoice_total) { 150 }
    let(:rows) do
      {
        "Storage" => {code: "storage", amount: 40},
        "Data exports" => {code: "data_exports", amount: 60},
        "Support" => {code: "support", amount: 100}
      }
    end

    it "leaves each fee whole, for the walk to cap what it pays" do
      expect(labelled_amounts).to eq([["Support", 100], ["Data exports", 60], ["Storage", 40]])
    end
  end

  context "with fees on two invoices" do
    let(:other_invoice) { create(:invoice, organization:, customer:, total_amount_cents: 1_000_000) }
    let(:rows) do
      {
        "Support" => {code: "support", amount: 101, credit_notes: BigDecimal("0.5")},
        "Data exports" => {code: "data_exports", amount: 101, credit_notes: BigDecimal("0.5"), invoice: other_invoice}
      }
    end

    it "rounds each invoice on its own running total" do
      expect(labelled_amounts).to eq([["Data exports", 101], ["Support", 101]]) # 100.5 rounded half up on each invoice
    end
  end

  context "with what the before-tax stage left" do
    subject(:amounts) { described_class.call(inputs, tax_application:, coverage_by_fee:, tax_by_fee:) }

    let(:invoice_taxes) { 20 }
    let(:rows) { {"Support" => {code: "support", amount: 100, tax: 20}} }
    let(:coverage_by_fee) { {fees.fetch("Support") => 40}.compare_by_identity }
    let(:tax_by_fee) { {fees.fetch("Support") => 12}.compare_by_identity }

    it "takes the sub total less the coverage, plus the tax on what is left" do
      expect(labelled_amounts).to eq([["Support", 100 - 40 + 12]]) # 40 paid before tax, 20% of the 60 left
    end

    context "with a fee of the open window" do
      let(:rows) { {"Support" => {code: "support", amount: 100, tax: 20, invoice: nil}} }

      it "takes the sub total less the coverage, plus the tax on what is left" do
        expect(labelled_amounts).to eq([["Support", 100 - 40 + 12]])
      end
    end

    context "with a credited fee" do
      let(:rows) { {"Support" => {code: "support", amount: 100, tax: 20, credit_notes: 10, invoice: nil}} }

      it "subtracts its credit notes" do
        expect(labelled_amounts).to eq([["Support", 100 - 40 + 12 - 10]])
      end
    end

    context "with a credit note on the invoice" do
      let(:invoice_total) { (2 * 1_003) + 401 - 1_000 }
      let(:invoice_taxes) { 401 } # 20% of 2,006, rounded once, while each fee's own tax rounds to 201
      let(:invoice_credit_notes) { 1_000 }
      let(:rows) do
        # As Credits::CreditNoteService spreads it: 1,000 over each fee with its own tax, divided by the invoice's 2,407
        share = BigDecimal(1_000 * (1_003 + 201)) / 2_407
        {
          "Support" => {code: "support", amount: 1_003, tax: 201, exact_tax: BigDecimal("200.65"), credit_notes: share},
          "Data exports" => {code: "data_exports", amount: 1_003, tax: 201, exact_tax: BigDecimal("200.55"), credit_notes: share}
        }
      end
      let(:coverage_by_fee) { {fees.fetch("Support") => 400}.compare_by_identity }
      let(:tax_by_fee) { {fees.fetch("Support") => BigDecimal("120.6")}.compare_by_identity } # 20% of the 603 left

      it "takes the coverage, the tax on what is left and the scaled share of the credit" do
        # Data exports, uncovered: 1,003 + the 200 booked for it - 500. Support: 1,003 - 400 + 120.6 - 500 = 223.6,
        # which the running total of 926.6 rounds up
        expect(labelled_amounts).to eq([["Data exports", 703], ["Support", 224]])
      end
    end

    context "without the tax on what is left" do
      let(:tax_by_fee) { {}.compare_by_identity }

      it "keeps the tax the invoice booked for the fee" do
        expect(labelled_amounts).to eq([["Support", 100 - 40 + 20]])
      end
    end

    context "with the before-tax stage" do
      let(:tax_application) { "tax_on_purchase" }

      it "ignores the coverage and the tax" do
        expect(labelled_amounts).to eq([["Support", 100]])
      end
    end

    context "with a fee fully covered" do
      let(:rows) do
        {
          "Support" => {code: "support", amount: 100, tax: 20},
          "Data exports" => {code: "data_exports", amount: 50}
        }
      end
      let(:coverage_by_fee) { {fees.fetch("Support") => 100}.compare_by_identity }
      let(:tax_by_fee) { {fees.fetch("Support") => 0}.compare_by_identity }

      it "leaves the fee out" do
        expect(labelled_amounts).to eq([["Data exports", 50]]) # Support: 100 - 100 + 0
      end
    end
  end

  context "with an unknown tax application" do
    let(:tax_application) { "tax_on_purchse" }

    it "raises" do
      expect { amounts }.to raise_error(ArgumentError, /tax_on_purchse/)
    end
  end
end
