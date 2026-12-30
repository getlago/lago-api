# frozen_string_literal: true

require "rails_helper"

describe CatalogWallets::OngoingBalance::EstimateService do
  subject(:result) { described_class.call(contract:, fee_inputs:, timestamp:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let_it_be(:contract, refind: true) { create(:contract, organization:, customer:) }
  let_it_be(:cards) do
    %w[api_calls platform storage support].to_h do |code|
      rate_card = create(:rate_card, organization:, product: create(:product, organization:), code:)
      [code, create(:contract_rate_card, organization:, contract:, rate_card:)]
    end
  end
  let_it_be(:rates) { cards.transform_values { |card| create(:rate_card_rate, organization:, rate_card: card.rate_card) } }

  let(:timestamp) { Time.zone.parse("2026-04-01T00:00:00Z") }
  let(:fee_inputs) { [input("support", 100, tax: 20)] }
  let(:wallets) do
    {"P" => funded_wallet("tax_on_purchase", 40, priority: 5), "K" => funded_wallet("tax_on_consumption", 300, priority: 1)}
  end

  before do
    wallets
    allow(CatalogWallets::OngoingBalance::RetaxService).to receive(:call).and_call_original
    allow(Fees::ApplyTaxesService).to receive(:call).and_call_original
  end

  def input(code, amount, tax: 0, invoice: nil, **fee_attributes)
    attributes = {
      organization:, subscription: nil, fee_type: :product, contract:, invoiceable: cards.fetch(code).rate_card.product,
      contract_rate_card: cards.fetch(code), rate_card_rate: rates.fetch(code), amount_cents: amount, precise_amount_cents: amount,
      taxes_amount_cents: tax, taxes_precise_amount_cents: tax, properties: {"from_datetime" => "2026-03-01T00:00:00Z"}, **fee_attributes
    }
    fee = invoice ? create(:fee, invoice:, **attributes) : build(:fee, invoice: nil, billing_entity: customer.billing_entity, **attributes)
    CatalogWallets::SpendingRules::FeeInput.new(fee:, window_started_at: Time.zone.parse("2026-03-01T00:00:00Z"))
  end

  def draft_invoice(total, tax: 0)
    create(:invoice, :draft, organization:, customer:, total_amount_cents: total, taxes_amount_cents: tax)
  end

  def funded_wallet(tax_application, cents, **attributes)
    create_wallet(tax_application, **attributes).tap { |wallet| create_entry(wallet, cents) }
  end

  def create_wallet(tax_application, **attributes)
    create(:catalog_wallet, organization:, customer:, contract:, tax_application:, **attributes)
  end

  def create_entry(wallet, cents, *traits, **attributes)
    create(
      :catalog_wallet_transaction, *traits,
      organization:, catalog_wallet: wallet, credit_amount_cents: cents, settled_at: Time.zone.parse("2026-03-10T00:00:00Z"), **attributes
    )
  end

  def only_product(wallet, code)
    create(:catalog_wallet_selector, organization:, catalog_wallet: wallet, selector_type: "product", fee_type: nil,
      product: cards.fetch(code).rate_card.product)
    wallet
  end

  def threshold(wallet)
    create(:catalog_wallet_credit_allocation, :ongoing_balance, organization:, catalog_wallet: wallet)
    wallet
  end

  def estimates
    labels = wallets.to_h { |label, wallet| [wallet.id, label] }
    result.estimates.to_h { |id, cents| [labels.fetch(id), cents] }
  end

  context "with a tax_on_purchase wallet before a tax_on_consumption wallet" do
    it "lets K pay what P left plus the tax on it, from the fee's own tax" do
      expect(result).to be_success
      expect(estimates).to eq("P" => 40, "K" => 100 - 40 + 12) # ongoing 40 - 40 = 0 and 300 - 72 = 228; 20% of the 60 left.
      expect(Fees::ApplyTaxesService).not_to have_received(:call)
    end

    context "with a draft fee" do
      let(:invoice) { draft_invoice(120, tax: 20) }
      let(:fee_inputs) { [input("support", 100, invoice:, tax: 20)] }

      it "lets K pay up to the invoice total less P's coverage and the tax no longer due" do
        expect(estimates).to eq("P" => 40, "K" => 120 - 40 - 8) # ongoing 0 and 228.
      end
    end

    context "with a draft whose total is below its fee's" do
      let(:invoice) { draft_invoice(110, tax: 20) }
      let(:fee_inputs) { [input("support", 100, invoice:, tax: 20)] }
      let(:wallets) do
        {
          "P" => funded_wallet("tax_on_purchase", 40, priority: 5),
          "K1" => funded_wallet("tax_on_consumption", 300, priority: 1),
          "K2" => funded_wallet("tax_on_consumption", 300, priority: 2)
        }
      end

      it "caps the after-tax stage at the total less P's coverage and the tax no longer due" do
        # cap 110 - 40 - (20 - 12) = 62 of the 72 due; K2, the last wallet covering Support, takes the 10 left.
        expect(estimates).to eq("P" => 40, "K1" => 62, "K2" => 72 - 62)
      end
    end

    context "with a fee whose precise tax differs from its rounded tax" do
      let(:fee_inputs) { [input("support", 100, tax: 20, taxes_precise_amount_cents: BigDecimal("15"))] }

      it "re-taxes from the fee's rounded tax, as the stage amount reads it" do
        expect(estimates).to eq("P" => 40, "K" => 100 - 40 + 12) # 20 * 60 / 100, never 15 * 60 / 100.
      end
    end

    context "with K limited to another product" do
      let(:wallets) do
        {"P" => funded_wallet("tax_on_purchase", 40, priority: 5), "K" => only_product(funded_wallet("tax_on_consumption", 300, priority: 1), "api_calls")}
      end

      it "leaves P the shortfall before tax, never the tax on it" do
        expect(estimates).to eq("P" => 40 + 60, "K" => 0) # P is the last wallet covering Support: 100 - 40 left before tax, not 60 + 12.
      end
    end

    context "with P as a threshold wallet" do
      let(:wallets) do
        {"P" => threshold(funded_wallet("tax_on_purchase", 40, priority: 5)), "K" => funded_wallet("tax_on_consumption", 300, priority: 1)}
      end

      it "counts what P absorbs as covered, so K pays nothing" do
        expect(estimates).to eq("P" => 100, "K" => 0) # ongoing 40 - 100 = -60 and 300.
      end
    end

    context "with a wallet created while the re-tax runs" do
      let(:wallets) do
        {"P" => funded_wallet("tax_on_purchase", 40, priority: 5), "K" => funded_wallet("tax_on_consumption", 300, priority: 2)}
      end
      let(:late_wallet) { funded_wallet("tax_on_consumption", 500, priority: 1) }

      before do
        allow(CatalogWallets::OngoingBalance::RetaxService).to receive(:call).and_wrap_original do |original, **arguments|
          original.call(**arguments).tap { late_wallet }
        end
      end

      it "leaves the new wallet for the next refresh" do
        expect(result).to be_success
        expect(result.estimates.keys).not_to include(late_wallet.id)
        expect(estimates).to eq("P" => 40, "K" => 0) # The new wallet comes first after tax and pays K's 72.
      end
    end

    context "with P holding nothing" do
      let(:wallets) { {"P" => create_wallet("tax_on_purchase"), "K" => funded_wallet("tax_on_consumption", 300)} }

      it "taxes once, as today" do
        expect(estimates).to eq("P" => 0, "K" => 100 + 20) # ongoing 0 and 180.
        expect(CatalogWallets::OngoingBalance::RetaxService).not_to have_received(:call)
      end
    end
  end

  context "with only a tax_on_consumption wallet" do
    let(:wallets) { {"K" => funded_wallet("tax_on_consumption", 300)} }

    before { allow(CatalogWallets::SpendingRules::ComputeService).to receive(:call!).and_call_original }

    it "pays each fee with its tax in one stage, without a re-tax" do
      expect(estimates).to eq("K" => 100 + 20) # ongoing 180.
      expect(CatalogWallets::SpendingRules::ComputeService).to have_received(:call!).once.with(hash_including(tax_application: "tax_on_consumption"))
      expect(CatalogWallets::OngoingBalance::RetaxService).not_to have_received(:call)
    end
  end

  context "with an arrears open window taxed 20%" do
    let(:fee_inputs) { [input("support", 50, tax: 10), input("api_calls", 150, tax: 30)] }
    let(:wallets) { {"W" => funded_wallet(tax_application, 300)} }

    context "with a tax_on_consumption wallet" do
      let(:tax_application) { "tax_on_consumption" }

      it "pays the fees with their tax" do
        expect(estimates).to eq("W" => 50 + 10 + 150 + 30) # ongoing 300 - 240 = 60.
      end
    end

    context "with a tax_on_purchase wallet" do
      let(:tax_application) { "tax_on_purchase" }

      it "pays the fees before tax, with no re-tax as no wallet pays after tax" do
        expect(estimates).to eq("W" => 50 + 150) # ongoing 300 - 200 = 100.
        expect(CatalogWallets::OngoingBalance::RetaxService).not_to have_received(:call)
      end
    end
  end

  context "with a tax_on_purchase wallet short of the fee" do
    let(:wallets) { {"P" => funded_wallet("tax_on_purchase", 40)} }

    it "gives it the shortfall before tax" do
      expect(estimates).to eq("P" => 100) # ongoing 40 - 100 = -60: 60 left before tax, never its 12 of tax.
    end
  end

  context "with a tax_on_consumption wallet short of the taxed fee" do
    let(:wallets) { {"K" => funded_wallet("tax_on_consumption", 50)} }

    it "gives it the shortfall after tax" do
      expect(estimates).to eq("K" => 50 + 70) # ongoing 50 - 120 = -70: it pays 50 of the fee's 100 + 20 of tax.
    end
  end

  context "with three wallets over two fees" do
    let(:fee_inputs) { [input("api_calls", 230), input("storage", storage)] }
    let(:storage) { 120 }
    let(:wallets) do
      {
        "W1" => only_product(funded_wallet("tax_on_consumption", 100, priority: 1), "api_calls"),
        "W2" => threshold(funded_wallet("tax_on_consumption", 200, priority: 2)),
        "W3" => funded_wallet("tax_on_consumption", 50, priority: 3)
      }
    end

    it "lets the threshold wallet absorb what is left on Storage" do
      expect(estimates).to eq("W1" => 100, "W2" => 130 + 70 + 50, "W3" => 0) # ongoing 0 / -50 / 50.
    end

    context "without an ongoing_balance credit allocation" do
      let(:storage) { 400 }
      let(:wallets) do
        {
          "W1" => only_product(funded_wallet("tax_on_consumption", 100, priority: 1), "api_calls"),
          "W2" => funded_wallet("tax_on_consumption", 200, priority: 2),
          "W3" => funded_wallet("tax_on_consumption", 50, priority: 3)
        }
      end

      it "gives the shortfall to the last wallet covering the fee" do
        expect(estimates).to eq("W1" => 100, "W2" => 130 + 70, "W3" => 50 + 280) # ongoing 0 / 0 / -280.
      end

      context "with a billing_cycle credit allocation" do
        before { create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: wallets["W2"]) }

        it "gives the shortfall to the last wallet covering the fee" do
          expect(estimates).to eq("W1" => 100, "W2" => 130 + 70, "W3" => 50 + 280) # ongoing 0 / 0 / -280.
        end
      end

      context "with a deleted ongoing_balance credit allocation" do
        before do
          create(:catalog_wallet_credit_allocation, :ongoing_balance, organization:, catalog_wallet: wallets["W2"], deleted_at: 1.day.ago)
        end

        it "gives the shortfall to the last wallet covering the fee" do
          expect(estimates).to eq("W1" => 100, "W2" => 130 + 70, "W3" => 50 + 280) # ongoing 0 / 0 / -280.
        end
      end
    end
  end

  context "with a threshold wallet restricted to Storage" do
    let(:fee_inputs) { [input("storage", 150), input("support", 30)] }
    let(:wallets) do
      {
        "W2" => threshold(only_product(funded_wallet("tax_on_consumption", 100, priority: 1), "storage")),
        "W3" => funded_wallet("tax_on_consumption", 50, priority: 2),
        "W4" => funded_wallet("tax_on_consumption", 100, priority: 3)
      }
    end

    it "lets later wallets keep their credit for the other fees" do
      expect(estimates).to eq("W2" => 100 + 50, "W3" => 30, "W4" => 0) # ongoing -50 / 20 / 100.
    end
  end

  context "with a fee no wallet covers" do
    let(:fee_inputs) { [input("api_calls", 30), input("storage", 80)] }
    let(:wallets) { {"W" => only_product(funded_wallet("tax_on_consumption", 100), "api_calls")} }

    it "gives its shortfall to no wallet" do
      expect(estimates).to eq("W" => 30) # ongoing 70.
    end
  end

  context "with a draft the wallets cannot cover" do
    let(:invoice) { draft_invoice(300) }
    let(:fee_inputs) { [input("api_calls", 250, invoice:), input("support", 50, invoice:)] }
    let(:wallets) do
      {"W1" => funded_wallet("tax_on_consumption", 100, priority: 1), "W2" => funded_wallet("tax_on_consumption", 50, priority: 2)}
    end

    it "gives the draft's shortfall to the last wallet covering its fees" do
      expect(estimates).to eq("W1" => 100, "W2" => 50 + 150) # ongoing 0 and -150: 300 due, 150 paid.
    end

    context "with a threshold wallet" do
      let(:wallets) do
        {"W1" => threshold(funded_wallet("tax_on_consumption", 100, priority: 1)), "W2" => funded_wallet("tax_on_consumption", 50, priority: 2)}
      end

      it "lets it absorb the draft's shortfall" do
        expect(estimates).to eq("W1" => 100 + 150 + 50, "W2" => 0) # ongoing -200 and 50.
      end
    end
  end

  context "with draft fees whose invoice split gives one of them a leftover tax cent" do
    let(:invoice) { draft_invoice(241, tax: 41) }
    let(:creation_order) { %w[storage support] }
    let(:fee_inputs) do
      created_at = creation_order.each_with_index.to_h { |code, index| [code, Time.zone.parse("2026-04-01T00:00:00Z") + index.seconds] }
      %w[storage support].map do |code|
        input(code, 100, tax: 21, invoice:, taxes_precise_amount_cents: BigDecimal("20.5"), created_at: created_at.fetch(code))
      end
    end
    let(:wallets) do
      {
        "Support" => only_product(funded_wallet("tax_on_consumption", 300, priority: 1), "support"),
        "Storage" => only_product(funded_wallet("tax_on_consumption", 300, priority: 2), "storage")
      }
    end

    it "prices each fee with its own tax, as v1's ongoing balance" do
      # 100 + 21 each; the invoice's 241 caps Storage at 120, and its last wallet takes the cent left.
      expect(estimates).to eq("Support" => 121, "Storage" => 120 + 1)
    end

    context "with the fees created the other way" do
      let(:creation_order) { %w[support storage] }

      it "gives the same estimates" do
        expect(estimates).to eq("Support" => 121, "Storage" => 120 + 1)
      end
    end
  end

  context "with wallets that take no part" do
    let(:fee_inputs) { [] }
    let(:wallets) { {"K" => create_wallet("tax_on_consumption")} }

    before do
      create_entry(create_wallet("tax_on_consumption", terminated_at: 1.day.ago), 500)
      create_entry(create_wallet("tax_on_consumption", deleted_at: 1.day.ago), 500)
      other_contract = create(:contract, organization:, customer:)
      create_entry(create(:catalog_wallet, organization:, customer:, contract: other_contract, tax_application: "tax_on_consumption"), 500)
    end

    it "estimates only the contract's live wallets, at 0 when they pay nothing" do
      expect(result.estimates).to eq(wallets["K"].id => 0)
    end
  end

  context "without wallets" do
    let(:wallets) { {} }

    it "returns no estimate" do
      expect(result.estimates).to eq({})
    end
  end

  context "when the customer is taxed by a provider" do
    let(:integration) { create(:anrok_integration, organization:) }
    let(:endpoint) { "https://api.nango.dev/action/trigger" }
    let(:fee_inputs) { [input("support", 100, tax: 10)] }

    before do
      create(:anrok_customer, integration:, customer:)
      create(:netsuite_collection_mapping, integration:, mapping_type: :fallback_item,
        settings: {external_id: "1", external_account_code: "11", external_name: ""})

      stub_request(:post, endpoint).to_return do |request|
        response = JSON.parse(File.read(Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/success_response.json")))
        provider_fee = response["succeededInvoices"].first["fees"].last
        response["succeededInvoices"].first["fees"] = JSON.parse(request.body)["input"].first["fees"].map do |item|
          tax = [item["amount_cents"] * 20 / 100, 10].min
          provider_fee.deep_dup.tap do |row|
            row.merge!("item_key" => item["item_key"], "amount_cents" => item["amount_cents"], "tax_amount_cents" => tax)
            row["tax_breakdown"].first["tax_amount"] = tax
          end
        end

        {body: response.to_json}
      end
    end

    it "lets K pay what P left plus the provider's tax on it" do
      expect(estimates).to eq("P" => 40, "K" => 60 + 10) # ongoing 0 and 230: min(20% of 60, 10), never pro-rata 6.
    end

    context "when the provider cannot tax what P left" do
      before do
        stub_request(:post, endpoint)
          .to_return(body: File.read(Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/failure_response.json")))
      end

      it "returns the provider failure" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ThirdPartyFailure)
        expect(result.estimates).to be_nil
      end
    end
  end
end
