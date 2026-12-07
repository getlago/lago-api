# frozen_string_literal: true

require "rails_helper"

describe CatalogWallets::SpendingRules::ComputeService do
  subject(:result) { described_class.call(fee_inputs:, tax_application:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let_it_be(:contract) { create(:contract, organization:, customer:) }
  let_it_be(:second_contract) { create(:contract, organization:, customer:) }
  let_it_be(:product) { create(:product, organization:) }
  let_it_be(:support_product) { create(:product, organization:) }
  let_it_be(:cards) do
    {
      "api_calls" => [contract, product],
      "data_exports" => [contract, product],
      "support" => [contract, support_product],
      "storage" => [second_contract, product]
    }.to_h do |code, (card_contract, card_product)|
      rate_card = create(:rate_card, organization:, product: card_product, code:)
      [code, create(:contract_rate_card, organization:, contract: card_contract, rate_card:)]
    end
  end
  let_it_be(:rates) { cards.transform_values { |card| create(:rate_card_rate, organization:, rate_card: card.rate_card) } }

  let(:window_started_at) { Time.zone.parse("2026-03-01T00:00:00Z") }
  let(:tax_application) { "tax_on_consumption" }
  let(:invoice_total) { 1_000_000 }
  let(:invoice) do
    create(:invoice, organization:, customer:, total_amount_cents: invoice_total, taxes_amount_cents: fee_rows.values.sum { it.fetch(:tax, 0) })
  end
  let(:fee_rows) do
    {
      "Support" => {code: "support", amount: 90, tax: 18},
      "Data exports" => {code: "data_exports", amount: 100}
    }
  end
  let(:input_order) { fee_rows.keys }
  let(:saved) { true }
  let(:fee_ids) { {} }
  let(:fees) { fee_rows.to_h { |label, row| [label, make_fee(row, fee_ids.slice(label).transform_keys { :id })] } }
  let(:fee_labels) { fees.each_with_object({}.compare_by_identity) { |(label, fee), labels| labels[fee] = label } }
  let(:fee_inputs) do
    input_order.map do |label|
      CatalogWallets::SpendingRules::FeeInput.new(fee: fees.fetch(label), window_started_at:, ranking_amount: BigDecimal("0"))
    end
  end

  let(:purchase_wallet) { create_wallet("tax_on_purchase") }
  let(:consumption_wallet) { create_wallet("tax_on_consumption") }
  let(:entries) { {"P" => create_entry(purchase_wallet, 100), "K" => create_entry(consumption_wallet, 60)} }
  let(:entry_labels) { entries.to_h { |label, entry| [entry.id, label] } }

  before { entries }

  def make_fee(row, id_attribute)
    attributes = {
      organization:,
      subscription: nil,
      fee_type: :product,
      invoiceable: product,
      contract: cards.fetch(row[:code]).contract,
      contract_rate_card: cards.fetch(row[:code]),
      rate_card_rate: rates.fetch(row[:code]),
      amount_cents: row[:amount],
      precise_amount_cents: row[:amount],
      taxes_amount_cents: row.fetch(:tax, 0),
      taxes_precise_amount_cents: row.fetch(:tax, 0),
      precise_credit_notes_amount_cents: row.fetch(:credit_notes, 0),
      properties: {"from_datetime" => "2026-03-01T00:00:00Z"}
    }

    if saved
      create(:fee, invoice:, **attributes, **id_attribute)
    else
      build(:fee, invoice: nil, billing_entity: customer.billing_entity, **attributes)
    end
  end

  def create_wallet(wallet_tax_application, **attributes)
    create(:catalog_wallet, organization:, customer:, contract:, tax_application: wallet_tax_application, **attributes)
  end

  def create_entry(wallet, cents, **attributes)
    create(
      :catalog_wallet_transaction,
      organization: wallet.organization,
      catalog_wallet: wallet,
      credit_amount_cents: cents,
      settled_at: Time.zone.parse("2026-03-10T00:00:00Z"),
      **attributes
    )
  end

  def labelled_rows
    result.wallet_spends.flat_map do |spend|
      spend.consumptions.map do |row|
        [entry_labels.fetch(row[:inbound_transaction].id), fee_labels.fetch(row[:fee]), row[:credit_amount_cents]]
      end
    end
  end

  def unpaid
    result.unpaid_amount_cents.to_h { |fee, cents| [fee_labels.fetch(fee), cents] }
  end

  context "with the before-tax stage" do
    let(:tax_application) { "tax_on_purchase" }

    it "lets only the tax_on_purchase wallet pay each fee before tax" do
      expect(labelled_rows).to eq([["P", "Data exports", 100]])
      expect(unpaid).to eq("Data exports" => 0, "Support" => 90)
    end

    context "with an invoice whose total is not computed yet" do
      let(:invoice_total) { 0 }

      it "pays each fee up to its amount before tax" do
        expect(labelled_rows).to eq([["P", "Data exports", 100]])
        expect(unpaid).to eq("Data exports" => 0, "Support" => 90)
      end
    end
  end

  context "with the after-tax stage" do
    let(:fee_rows) do
      {
        "Support" => {code: "support", amount: 90, tax: 18},
        "Data exports" => {code: "data_exports", amount: 50}
      }
    end

    it "lets only the tax_on_consumption wallet pay each fee with its tax" do
      expect(labelled_rows).to eq([["K", "Support", 60]])
      expect(unpaid).to eq("Support" => 90 + 18 - 60, "Data exports" => 50)
    end

    it "gives each wallet's rows and total" do
      expect(result.wallet_spends.map { [it.wallet.id, it.amount_cents] }).to eq([[consumption_wallet.id, 60]])
    end
  end

  context "with two wallets of the stage" do
    let(:first_wallet) { create_wallet("tax_on_consumption", priority: 10) }
    let(:second_wallet) { create_wallet("tax_on_consumption", priority: 20, created_at: 1.day.ago) }
    let(:entries) do
      {
        "first bought" => create_entry(first_wallet, 50, purchase_amount_cents: 50, created_at: 2.days.ago),
        "first free" => create_entry(first_wallet, 30),
        "second" => create_entry(second_wallet, 100)
      }
    end

    it "walks the wallets by priority and each wallet's free credit first" do
      expect(labelled_rows).to eq(
        [["first free", "Support", 30], ["first bought", "Support", 50], ["second", "Support", 28], ["second", "Data exports", 72]]
      )
      expect(result.wallet_spends.map { it.wallet.id }).to eq([first_wallet.id, second_wallet.id])
    end
  end

  context "with wallets that take no part" do
    let(:other_organization) { create(:organization) }
    let(:entries) do
      {
        "terminated" => create_entry(create_wallet("tax_on_consumption", terminated_at: 1.day.ago), 500),
        "deleted" => create_entry(create_wallet("tax_on_consumption", deleted_at: 1.day.ago), 500),
        "other organization" => create_entry(create_wallet("tax_on_consumption", organization: other_organization), 500),
        "spent" => create_entry(create_wallet("tax_on_consumption"), 500, remaining_credit_amount_cents: 0),
        "K" => create_entry(consumption_wallet, 60)
      }
    end

    before { allow(CatalogWallets::SpendingRules::Walk).to receive(:call).and_call_original }

    it "takes nothing from them" do
      expect(labelled_rows).to eq([["K", "Support", 60]])
    end

    it "walks no wallet of another organization" do
      result

      expect(CatalogWallets::SpendingRules::Walk).to have_received(:call)
        .with(hash_including(entries_by_wallet: satisfy { |wallets| wallets.keys.map(&:organization_id).uniq == [organization.id] }))
    end
  end

  context "with entries that cannot be spent" do
    let(:entries) do
      {
        "K" => create_entry(consumption_wallet, 60),
        "pending" => create_entry(consumption_wallet, 500, status: "pending", settled_at: nil),
        "outbound" => create_entry(
          consumption_wallet, 500,
          direction: "outbound", reason: "invoice_application", purchase_amount_cents: nil, remaining_credit_amount_cents: nil, invoice:
        )
      }
    end

    before { allow(CatalogWallets::SpendingRules::Walk).to receive(:call).and_call_original }

    it "never loads them" do
      result

      expect(CatalogWallets::SpendingRules::Walk).to have_received(:call)
        .with(hash_including(entries_by_wallet: satisfy { |wallets| wallets.values.flatten.map(&:id) == [entries["K"].id] }))
    end
  end

  context "with an entry recorded under another organization" do
    let(:other_organization) { create(:organization) }
    let(:entries) do
      {"K" => create_entry(consumption_wallet, 60), "other organization" => create_entry(consumption_wallet, 500, organization: other_organization)}
    end

    it "takes nothing from it" do
      expect(labelled_rows).to eq([["K", "Support", 60]])
    end
  end

  context "with a fee of a second contract on the invoice" do
    let(:fee_rows) do
      {
        "Support" => {code: "support", amount: 90, tax: 18},
        "Data exports" => {code: "data_exports", amount: 100},
        "Storage" => {code: "storage", amount: 40}
      }
    end
    let(:second_contract_wallet) { create_wallet("tax_on_consumption", contract: second_contract) }
    let(:entries) { {"K" => create_entry(consumption_wallet, 60), "second contract" => create_entry(second_contract_wallet, 500)} }

    it "lets only that contract's wallet pay it" do
      expect(labelled_rows).to eq([["K", "Support", 60], ["second contract", "Storage", 40]])
      expect(unpaid).to eq("Support" => 48, "Data exports" => 100, "Storage" => 0)
    end

    context "with a wallet of a contract without fees" do
      let(:third_contract) { create(:contract, organization:, customer:) }
      let(:third_contract_entry) { create_entry(create_wallet("tax_on_consumption", contract: third_contract), 500) }

      before do
        third_contract_entry
        allow(CatalogWallets::SpendingRules::EntryEligibility).to receive(:eligible?).and_call_original
      end

      it "never walks its entries" do
        result

        expect(CatalogWallets::SpendingRules::EntryEligibility)
          .not_to have_received(:eligible?).with(have_attributes(id: third_contract_entry.id), anything)
      end
    end
  end

  context "with a credit purchase fee on the invoice" do
    let(:credit_purchase_fee) { create(:credit_purchase_fee, organization:, invoice:, amount_cents: 500, precise_amount_cents: 500) }
    let(:fee_inputs) do
      super() + [CatalogWallets::SpendingRules::FeeInput.new(fee: credit_purchase_fee, window_started_at:, ranking_amount: BigDecimal("0"))]
    end

    it "pays only the product fees and leaves it out of the unpaid amounts" do
      expect(labelled_rows).to eq([["K", "Support", 60]])
      expect(unpaid).to eq("Support" => 90 + 18 - 60, "Data exports" => 100)
    end
  end

  context "with an invoice total below its fees" do
    let(:invoice_total) { 150 }
    let(:fee_rows) do
      {
        "API calls" => {code: "api_calls", amount: 100},
        "Support" => {code: "support", amount: 100}
      }
    end
    let(:support_wallet) { create_wallet("tax_on_consumption") }
    let(:entries) { {"Support credit" => create_entry(support_wallet, 500)} }

    before do
      create(:catalog_wallet_selector, organization:, catalog_wallet: support_wallet, selector_type: "product", fee_type: nil, product: support_product)
    end

    it "caps what the wallets pay, not what each fee is due" do
      expect(labelled_rows).to eq([["Support credit", "Support", 100]])
      expect(unpaid).to eq("API calls" => 100, "Support" => 0)
    end
  end

  context "with an invoice cap" do
    subject(:result) { described_class.call(fee_inputs:, tax_application:, invoice_caps:) }

    let(:invoice_caps) { {invoice => 40} }

    it "pays up to the cap, not the invoice total" do
      expect(labelled_rows).to eq([["K", "Support", 40]])
      expect(unpaid).to eq("Support" => 90 + 18 - 40, "Data exports" => 100)
    end

    context "with the before-tax stage" do
      let(:tax_application) { "tax_on_purchase" }
      let(:invoice_total) { 0 }
      let(:invoice_caps) { {invoice => 70} }

      it "pays up to the cap, not what the fees are due" do
        expect(labelled_rows).to eq([["P", "Data exports", 70]])
        expect(unpaid).to eq("Data exports" => 100 - 70, "Support" => 90)
      end
    end
  end

  context "with a fee fully credited" do
    let(:fee_rows) do
      {
        "Support" => {code: "support", amount: 90, tax: 18, credit_notes: 108},
        "Data exports" => {code: "data_exports", amount: 100}
      }
    end

    it "lists every fee as unpaid, the credited one at 0" do
      expect(unpaid).to eq("Support" => 0, "Data exports" => 100 - 60)
      expect(result.unpaid_amount_cents).to be_compare_by_identity
    end
  end

  it "writes nothing" do
    expect { result }
      .to not_change(CatalogWalletTransaction, :count)
      .and not_change(CatalogWalletConsumption, :count)

    expect(result.wallet_spends).not_to be_empty
    expect(entries.values.map { it.reload.remaining_credit_amount_cents }).to eq([100, 60])
  end

  context "with a fee whose amount rounds to zero" do
    let(:saved) { false }
    let(:fee_rows) do
      {
        "Support" => {code: "support", amount: 100, credit_notes: BigDecimal("99.6")},
        "Data exports" => {code: "data_exports", amount: 100}
      }
    end

    it "pays nothing of it and lists it as unpaid at 0" do
      expect(labelled_rows).to eq([["K", "Data exports", 60]])
      expect(unpaid).to eq("Support" => 0, "Data exports" => 100 - 60)
    end
  end

  context "with fees of the same amount" do
    let(:fee_rows) do
      {
        "API calls" => {code: "api_calls", amount: 100},
        "Data exports" => {code: "data_exports", amount: 100},
        "Support" => {code: "support", amount: 100}
      }
    end
    let(:entries) { {"K" => create_entry(consumption_wallet, 250)} }
    let(:expected_rows) { [["K", "API calls", 100], ["K", "Data exports", 100], ["K", "Support", 50]] }

    it "orders them by rate card code" do
      expect(labelled_rows).to eq(expected_rows)
    end

    context "with the fee inputs shuffled" do
      let(:input_order) { ["Support", "API calls", "Data exports"] }

      it "gives the same rows" do
        expect(labelled_rows).to eq(expected_rows)
      end
    end

    context "with the fees recreated with ids in label order" do
      let(:fee_ids) { {"API calls" => "00000000-0000-4000-8000-000000000001", "Support" => "ffffffff-ffff-4fff-bfff-ffffffffffff"} }

      it "gives the same rows" do
        expect(labelled_rows).to eq(expected_rows)
      end
    end

    context "with the fees recreated with ids in reverse label order" do
      let(:fee_ids) { {"API calls" => "ffffffff-ffff-4fff-bfff-ffffffffffff", "Support" => "00000000-0000-4000-8000-000000000001"} }

      it "gives the same rows" do
        expect(labelled_rows).to eq(expected_rows)
      end
    end

    context "with unsaved fees of the open window" do
      let(:saved) { false }

      it "gives the same rows as their saved twins" do
        expect(labelled_rows).to eq(expected_rows)
        expect(fees.values).to all(be_new_record)
      end
    end
  end

  context "with a credit note spread over three fees" do
    let(:invoice_total) { 2_000 }
    let(:fee_rows) do
      %w[api_calls data_exports support].to_h do |code|
        [code.humanize.sub("Api", "API"), {code:, amount: 1_000, credit_notes: BigDecimal("333.33333")}]
      end
    end
    let(:consumption_wallet) { create_wallet("tax_on_consumption", balance_cents: 5_000) }
    let(:entries) { {"K" => create_entry(consumption_wallet, 5_000)} }

    it "rounds the rows on the running total" do
      expect(labelled_rows).to eq([["K", "API calls", 667], ["K", "Data exports", 666], ["K", "Support", 667]])
    end

    context "with an invoice total one cent below the rounded rows" do
      let(:invoice_total) { 1_999 }

      it "stops at the invoice total" do
        expect(labelled_rows).to eq([["K", "API calls", 667], ["K", "Data exports", 666], ["K", "Support", 666]]) # 1,999 - 667 - 666
        expect(unpaid).to eq("API calls" => 0, "Data exports" => 0, "Support" => 1)
      end
    end

    it "gives rows the ledger debits" do
      spend = result.wallet_spends.sole

      expect do
        CatalogWallets::Ledger::DebitService.call!(
          wallet: spend.wallet, reason: :invoice_application, invoice:, consumptions: spend.consumptions
        )
      end.to change { consumption_wallet.reload.balance_cents }.from(5_000).to(5_000 - spend.amount_cents)
      expect(spend.amount_cents).to eq(2_000)
    end
  end

  context "with three wallets over several fees", :bullet do
    let(:fee_rows) do
      {
        "API calls" => {code: "api_calls", amount: 100},
        "Data exports" => {code: "data_exports", amount: 100},
        "Support" => {code: "support", amount: 100}
      }
    end
    let(:fee_inputs) do
      Fee.where(id: fees.values.map(&:id)).map do |fee|
        CatalogWallets::SpendingRules::FeeInput.new(fee:, window_started_at:, ranking_amount: BigDecimal("0"))
      end
    end
    let(:metered_wallet) { create_wallet("tax_on_consumption") }
    let(:entries) do
      [metered_wallet, create_wallet("tax_on_consumption"), create_wallet("tax_on_consumption")]
        .flat_map { |wallet| [create_entry(wallet, 20), create_entry(wallet, 20)] }
    end
    let(:selector) do
      create(:catalog_wallet_selector, organization:, catalog_wallet: metered_wallet, selector_type: "fee_type", fee_type: "metered")
    end

    before do
      selector
      fees
    end

    it "loads the wallets, entries and fees without N+1 queries" do
      expect(result.wallet_spends.map(&:amount_cents)).to eq([40, 40, 40])
    end
  end

  it "absorbs nothing by default" do
    expect(result.absorptions).to eq([])
  end

  context "with an absorbing wallet" do
    subject(:result) { described_class.call(fee_inputs:, tax_application:, absorbing_wallet_ids:) }

    let(:saved) { false }
    let(:fee_rows) { {"Data exports" => {code: "data_exports", amount: 100}} }
    let(:absorbing_wallet_ids) { [consumption_wallet.id] }

    def absorptions
      result.absorptions.map { [it.wallet.id, fee_labels.fetch(it.fee), it.amount_cents] }
    end

    it "lets it take what is left on an unsaved fee" do
      expect(labelled_rows).to eq([["K", "Data exports", 60]])
      expect(absorptions).to eq([[consumption_wallet.id, "Data exports", 100 - 60]])
      expect(unpaid).to eq("Data exports" => 0)
    end

    context "with a threshold wallet without entries" do
      let(:consumption_wallet) { create_wallet("tax_on_consumption", priority: 1) }
      let(:threshold_wallet) { create_wallet("tax_on_consumption", priority: 2) }
      let(:absorbing_wallet_ids) { [threshold_wallet.id] }

      it "walks it" do
        expect(labelled_rows).to eq([["K", "Data exports", 60]])
        expect(absorptions).to eq([[threshold_wallet.id, "Data exports", 100 - 60]])
      end
    end
  end

  context "with what the before-tax stage left" do
    subject(:result) do
      described_class.call(fee_inputs:, tax_application:, coverage_by_fee:, tax_by_fee:, invoice_caps:)
    end

    let(:fee_rows) { {"Data exports" => {code: "data_exports", amount: 100, tax: 20}} }
    let(:invoice_total) { 100 + 20 }
    let(:entries) { {"K" => create_entry(consumption_wallet, 300)} }
    let(:coverage_by_fee) { {fees.fetch("Data exports") => 40}.compare_by_identity }
    let(:tax_by_fee) { {fees.fetch("Data exports") => 12}.compare_by_identity }
    let(:invoice_caps) { {invoice => 120 - 40 - 8} } # total less P's 40 less the 20% tax on it

    it "pays what P left with its tax" do
      expect(labelled_rows).to eq([["K", "Data exports", 100 - 40 + 12]])
      expect(unpaid).to eq("Data exports" => 0)
    end

    context "with a cap below what is due" do
      let(:invoice_caps) { {invoice => 50} }

      it "pays up to the cap" do
        expect(labelled_rows).to eq([["K", "Data exports", 50]])
        expect(unpaid).to eq("Data exports" => 72 - 50)
      end
    end
  end

  context "with no fee input" do
    let(:fee_inputs) { [] }

    it "returns no row without a query" do
      expect(capture_sql { result }).to be_empty
      expect(result.wallet_spends).to eq([])
      expect(result.unpaid_amount_cents).to eq({}).and be_compare_by_identity
    end
  end

  context "with an unknown tax application" do
    let(:tax_application) { "tax_on_purchse" }

    it "raises" do
      expect { result }.to raise_error(ArgumentError, /tax_on_purchse/)
    end

    context "with no fee input" do
      let(:fee_inputs) { [] }

      it "raises" do
        expect { result }.to raise_error(ArgumentError, /tax_on_purchse/)
      end
    end
  end
end
