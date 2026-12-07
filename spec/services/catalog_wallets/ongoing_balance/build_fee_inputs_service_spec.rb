# frozen_string_literal: true

require "rails_helper"

describe CatalogWallets::OngoingBalance::BuildFeeInputsService do
  subject(:result) { described_class.call(contract:, timestamp:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:, timezone: "UTC", currency: "EUR") }
  let(:contract) { create(:contract, organization:, customer:, started_at: Time.zone.parse("2027-01-01")) }
  let(:timestamp) { Time.zone.parse("2027-02-10 12:00:00") }
  let(:support_card) { create_card(create(:rate_card, organization:, product: create(:product, :fixed, organization:), currency: "EUR")) }
  let(:platform_card) do
    create_card(create(:rate_card, :advance, organization:, product: create(:product, :fixed, organization:), currency: "EUR"))
  end

  before do
    support_card
    platform_card
  end

  def create_card(rate_card, card_contract = contract)
    create(:rate_card_rate, organization:, rate_card:, effective_from: Time.zone.parse("2027-01-01"), rate_properties: {"amount" => "50"})
    create(:contract_rate_card, organization:, contract: card_contract, rate_card:, units: 1,
      effective_date: Date.new(2027, 1, 1), billing_anchor_date: Date.new(2027, 1, 1))
  end

  def create_operation(invoice, card, started_at, ended_at)
    create(:billing_operation, organization:, customer:, invoice:, contract_rate_card: card,
      target_cycle_started_at: Time.zone.parse(started_at), coverage_started_at: Time.zone.parse(started_at),
      coverage_ended_at: Time.zone.parse(ended_at))
  end

  def create_draft_fee(invoice, card, from)
    create(:fee, invoice:, organization:, subscription: nil, fee_type: :product, invoiceable: card.rate_card.product,
      contract: card.contract, contract_rate_card: card, rate_card_rate: card.rate_card.rates.sole, properties: {"from_datetime" => Time.zone.parse(from).iso8601(6)})
  end

  def draft_window_ends
    result.fee_inputs.select { it.fee.persisted? }.to_h { [it.fee, it.window_ended_at] }
  end

  it "gives the arrears card's unsaved fee with its obligation's coverage" do
    input = result.fee_inputs.sole

    expect(input.fee).to be_new_record
    expect(input.fee).to have_attributes(contract_rate_card: support_card, amount_cents: 5000)
    expect(input).to have_attributes(
      window_started_at: Time.zone.parse("2027-02-01"), window_ended_at: Time.zone.parse("2027-03-01"), ranking_amount: BigDecimal(0)
    )
  end

  it "prices the open window taxed from cached rates, arrears cards only" do
    allow(Contracts::CurrentUsageService).to receive(:call).and_call_original

    result

    expect(Contracts::CurrentUsageService).to have_received(:call).with(
      contract:, timestamp:, apply_taxes: true, reuse_tax_rates: true, arrears_only: true, raise_transient_provider_errors: false
    )
  end

  context "when transient provider errors are raised to the caller" do
    subject(:result) { described_class.call(contract:, timestamp:, raise_transient_provider_errors: true) }

    before { allow(Contracts::CurrentUsageService).to receive(:call).and_call_original }

    it "passes the option to the usage pricing" do
      expect(result).to be_success
      expect(Contracts::CurrentUsageService).to have_received(:call).with(hash_including(raise_transient_provider_errors: true))
    end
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
      create_operation(draft, support_card, "2027-03-01", "2027-04-01")
      create_operation(draft, support_card, "2027-04-01", "2027-05-01")
      march_fee
      april_fee
    end

    it "gives each fee the coverage end of the operation holding its segment start" do
      expect(draft_window_ends).to eq(march_fee => Time.zone.parse("2027-04-01"), april_fee => Time.zone.parse("2027-05-01"))
    end

    it "loads each draft's fees with them, before the tax step reads the booked tax split" do
      expect(result.fee_inputs.select { it.fee.persisted? }.map { it.fee.invoice.fees.loaded? }).to eq([true, true])
    end

    it "gives each fee the coverage start of that operation" do
      starts = result.fee_inputs.select { it.fee.persisted? }.to_h { [it.fee, it.window_started_at] }

      expect(starts).to eq(march_fee => Time.zone.parse("2027-03-01"), april_fee => Time.zone.parse("2027-04-01"))
    end

    it "keeps the open window's fee" do
      expect(result.fee_inputs.reject { it.fee.persisted? }.map { it.fee.contract_rate_card }).to eq([support_card])
    end

    context "with another draft holding an operation for the same card" do
      let(:second_draft) { create(:invoice, :draft, organization:, customer:, total_amount_cents: 10_000) }
      let(:second_draft_fee) { create_draft_fee(second_draft, support_card, "2027-03-01") }

      before do
        create_operation(second_draft, support_card, "2027-03-01", "2027-06-01")
        second_draft_fee
      end

      it "reads each fee's window end from its own invoice's operations" do
        expect(draft_window_ends).to eq(
          march_fee => Time.zone.parse("2027-04-01"),
          april_fee => Time.zone.parse("2027-05-01"),
          second_draft_fee => Time.zone.parse("2027-06-01")
        )
      end
    end

    context "with a fee past every operation's coverage" do
      before { create_draft_fee(draft, support_card, "2027-05-01") }

      it "leaves the fee out" do
        expect(draft_window_ends.keys).to contain_exactly(march_fee, april_fee)
      end
    end

    context "with a fee before every operation's coverage" do
      before { create_draft_fee(draft, support_card, "2027-02-01") }

      it "leaves the fee out" do
        expect(draft_window_ends.keys).to contain_exactly(march_fee, april_fee)
      end
    end

    context "with a fee whose card has no operation on the invoice" do
      before { create_draft_fee(draft, platform_card, "2027-03-01") }

      it "leaves the fee out" do
        expect(draft_window_ends.keys).to contain_exactly(march_fee, april_fee)
      end
    end

    shared_examples "a fee that never counts" do
      before do
        create_operation(excluded_invoice, excluded_card, "2027-03-01", "2027-04-01")
        create_draft_fee(excluded_invoice, excluded_card, "2027-03-01")
      end

      it "leaves the fee out" do
        expect(draft_window_ends.keys).to contain_exactly(march_fee, april_fee)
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

      before do
        create_operation(pending_draft, support_card, "2027-03-01", "2027-06-01")
        pending_draft_fee
      end

      it "counts its fee" do
        expect(draft_window_ends).to include(pending_draft_fee => Time.zone.parse("2027-06-01"))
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
