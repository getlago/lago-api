# frozen_string_literal: true

require "rails_helper"

describe CatalogWallets::OngoingBalance::BuildFeeInputsService do
  subject(:result) { described_class.call(contract:, timestamp:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:, timezone: "UTC", currency: "EUR") }
  let_it_be(:contract) { create(:contract, organization:, customer:, started_at: Time.zone.parse("2027-01-01")) }
  let_it_be(:support_card) { create_card(create(:rate_card, organization:, product: create(:product, :fixed, organization:), currency: "EUR")) }
  let_it_be(:platform_card) do
    create_card(create(:rate_card, :advance, organization:, product: create(:product, :fixed, organization:), currency: "EUR"))
  end

  let(:timestamp) { Time.zone.parse("2027-02-10 12:00:00") }

  def create_card(rate_card, card_contract = contract)
    create(:rate_card_rate, organization:, rate_card:, effective_from: Time.zone.parse("2027-01-01"), rate_properties: {"amount" => "50"})
    create(:contract_rate_card, organization:, contract: card_contract, rate_card:, units: 1,
      effective_date: Date.new(2027, 1, 1), billing_anchor_date: Date.new(2027, 1, 1))
  end

  def create_draft_fee(invoice, card, from, **attributes)
    create(:fee, invoice:, organization:, subscription: nil, fee_type: :product, invoiceable: card.rate_card.product,
      contract: card.contract, contract_rate_card: card, rate_card_rate: card.rate_card.rates.sole, properties: {"from_datetime" => Time.zone.parse(from).iso8601(6)}, **attributes)
  end

  def draft_window_starts
    result.fee_inputs.select { it.fee.persisted? }.to_h { [it.fee, it.window_started_at] }
  end

  it "gives the arrears card's unsaved fee with its obligation's coverage start" do
    input = result.fee_inputs.sole

    expect(input.fee).to be_new_record
    expect(input.fee).to have_attributes(contract_rate_card: support_card, amount_cents: 5000)
    expect(input).to have_attributes(window_started_at: Time.zone.parse("2027-02-01"))
  end

  it "prices the open window from the usage buckets, taxed from cached rates, arrears cards only" do
    allow(Contracts::CurrentUsageService).to receive(:call).and_call_original

    result

    expect(Contracts::CurrentUsageService).to have_received(:call).with(
      contract:, timestamp:, apply_taxes: true, use_usage_buckets: true, reuse_tax_rates: true, arrears_only: true,
      rescue_tax_provider_errors: false
    )
  end

  context "when the open window cannot be priced" do
    before do
      allow(Contracts::CurrentUsageService).to receive(:call).and_return(
        Contracts::CurrentUsageService::Result.new.third_party_failure!(third_party: "anrok", error_code: "timeout", error_message: "timeout")
      )
    end

    it "returns the usage failure" do
      expect(result).to be_failure
      expect(result.error).to be_a(BaseService::ThirdPartyFailure)
      expect(result.error).to have_attributes(third_party: "anrok", error_code: "timeout")
      expect(result.fee_inputs).to be_nil
    end
  end

  context "with a draft invoice" do
    let(:draft) { create(:invoice, :draft, organization:, customer:, total_amount_cents: 10_000) }
    let(:march_fee) { create_draft_fee(draft, support_card, "2027-03-01") }
    let(:april_fee) { create_draft_fee(draft, support_card, "2027-04-01") }

    before do
      march_fee
      april_fee
    end

    it "gives the draft's periodic fees without a window start, as the payment of the invoice does" do
      expect(draft_window_starts).to eq(march_fee => nil, april_fee => nil)
    end

    it "keeps the open window's fee" do
      expect(result.fee_inputs.reject { it.fee.persisted? }.map { it.fee.contract_rate_card }).to eq([support_card])
    end

    context "with a fee priced from an event" do
      let(:event_fee) do
        create_draft_fee(draft, support_card, "2027-03-15", pay_in_advance: true, pay_in_advance_event_transaction_id: "event_1")
      end

      before { event_fee }

      it "gives that fee its own window start" do
        expect(draft_window_starts).to eq(march_fee => nil, april_fee => nil, event_fee => Time.zone.parse("2027-03-15"))
      end
    end

    context "with another card's fee on the draft" do
      let(:platform_fee) { create_draft_fee(draft, platform_card, "2027-03-01") }

      before { platform_fee }

      it "counts the advance card's fee too" do
        expect(draft_window_starts.keys).to contain_exactly(march_fee, april_fee, platform_fee)
      end
    end

    shared_examples "a fee that never counts" do
      before { create_draft_fee(excluded_invoice, excluded_card, "2027-03-01") }

      it "leaves the fee out" do
        expect(draft_window_starts.keys).to contain_exactly(march_fee, april_fee)
      end
    end

    context "with a finalized invoice" do
      let(:excluded_invoice) { create(:invoice, organization:, customer:, status: :finalized, total_amount_cents: 10_000) }
      let(:excluded_card) { support_card }

      it_behaves_like "a fee that never counts"
    end

    context "with a credit purchase draft" do
      let(:excluded_invoice) { create(:invoice, :draft, :credit_purchase, organization:, customer:, total_amount_cents: 10_000) }
      let(:excluded_card) { support_card }

      it_behaves_like "a fee that never counts"
    end

    context "with a zero-total draft" do
      let(:excluded_invoice) { create(:invoice, :draft, organization:, customer:, total_amount_cents: 0) }
      let(:excluded_card) { support_card }

      it_behaves_like "a fee that never counts"
    end

    context "with a draft waiting for provider taxes" do
      let(:pending_draft) { create(:invoice, :draft, organization:, customer:, tax_status: :pending, total_amount_cents: 10_000) }
      let(:pending_draft_fee) { create_draft_fee(pending_draft, support_card, "2027-03-01") }

      before { pending_draft_fee }

      it "counts its fee" do
        expect(draft_window_starts.keys).to contain_exactly(march_fee, april_fee, pending_draft_fee)
      end
    end

    context "with another contract's fee on the same draft" do
      let(:other_contract) { create(:contract, organization:, customer:, started_at: Time.zone.parse("2027-01-01")) }
      let(:excluded_invoice) { draft }
      let(:excluded_card) { create_card(create(:rate_card, organization:, product: create(:product, :fixed, organization:), currency: "EUR"), other_contract) }

      it_behaves_like "a fee that never counts"
    end
  end
end
