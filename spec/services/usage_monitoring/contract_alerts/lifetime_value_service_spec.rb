# frozen_string_literal: true

require "rails_helper"

RSpec.describe UsageMonitoring::ContractAlerts::LifetimeValueService do
  subject(:result) { described_class.call(alert:, usage:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:, currency: "EUR") }
  let_it_be(:contract) { create(:contract, organization:, customer:, started_at: Time.utc(2026, 1, 1)) }
  let_it_be(:draft) { create(:invoice, :draft, organization:, customer:) }
  let_it_be(:finalized) { create(:invoice, organization:, customer:, status: :finalized) }

  let(:now) { Time.utc(2026, 3, 10) }
  let(:billable_metric) { create(:billable_metric, organization:) }
  let(:llm_tokens) { create(:product, organization:, billable_metric:) }
  let(:card) { card_of(llm_tokens) }
  let(:alert) do
    create(:contract_usage_units_alert, :lifetime, organization:, contract_external_id: contract.external_id, product: llm_tokens)
  end
  let(:rate_card_usages) { [] }
  let(:usage) do
    Contracts::CurrentUsageService::Result.new.tap do
      it.contract = contract
      it.rate_card_usages = rate_card_usages
    end
  end
  let(:calendar) do
    Billing::Calendar.new(anchor_date: Date.new(2026, 1, 1), interval: Billing::Interval.new(count: 1, unit: :month), timezone: "UTC")
  end

  before { travel_to(now) }

  def card_of(product, product_filter = nil, on: contract, **rate_card)
    create(:contract_rate_card, organization:, contract: on, rate_card: create(:rate_card, organization:, product:, product_filter:, **rate_card))
  end

  # A fee of one closed period, stored as billing stores it: `to` is the period's exclusive end
  def billed(contract_rate_card, from, to, units: 0, amount_cents: 0, events_count: 1, invoice: draft, properties: nil, **attributes)
    from = Time.zone.parse(from)
    to = Time.zone.parse(to)
    properties ||= {
      "charges_from_datetime" => from.utc.iso8601(6),
      "charges_to_datetime" => BillingSegment.inclusive_end(to).utc.iso8601(6),
      "charges_duration" => Billing::Days.between(from, to, timezone: "UTC")
    }
    rate_card = contract_rate_card.rate_card
    create(
      :product_fee,
      organization:, billing_entity: customer.billing_entity, invoice:, subscription: nil,
      rate_card_rate: rate_card.rates.first || create(:rate_card_rate, organization:, rate_card:),
      contract: contract_rate_card.contract, contract_rate_card:, product_filter_id: rate_card.product_filter_id,
      units:, amount_cents:, events_count:, properties:, **attributes
    )
  end

  # A fee paid in advance for one event, kept off invoices: its period is the event's instant
  def paid_in_advance(contract_rate_card, at, invoice: nil)
    at = Time.zone.parse(at).utc.iso8601(6)
    billed(
      contract_rate_card, at, at, units: 1, invoice:, pay_in_advance: true,
      properties: {"charges_from_datetime" => at, "charges_to_datetime" => at, "charges_duration" => 0}
    )
  end

  # The operation that billed a closed period, with the cycle days it snapshotted
  def billed_by(contract_rate_card, from, to, cycle_duration_in_days:, invoice: draft)
    from = Time.zone.parse(from)
    to = Time.zone.parse(to)
    create(
      :billing_operation,
      organization:, contract_rate_card:, customer:, invoice:, action_type: "close_metered_arrears",
      reason: :periodic_continuation, target_cycle_started_at: from, coverage_started_at: from, coverage_ended_at: to,
      cycle_duration_in_days:, billing_at: to, processed_at: to
    )
  end

  # The open window of a card as the contract interval reads it: one [from, to, fees] per segment. A card billed per
  # segment reads one segment of a cycle that started earlier.
  def open_read(contract_rate_card, *segments, cycle_started_at: nil)
    slices = segments.map do |from, to, _fees|
      Billing::Segments::Slice.new(started_at: Time.zone.parse(from), ended_at: Time.zone.parse(to), rate: nil)
    end
    cycle_started_at = cycle_started_at ? Time.zone.parse(cycle_started_at) : slices.first.started_at
    cycle = Billing::Cycle.new(index: 0, started_at: cycle_started_at, ended_at: slices.last.ended_at, phase: nil, calendar:)
    usage_segments = slices.zip(segments).map do |slice, (_from, _to, fees)|
      billing_segment = BillingSegment.new(
        contract: contract_rate_card.contract, contract_rate_card:, rate_properties: {},
        started_at: slice.started_at, ended_at: BillingSegment.inclusive_end(slice.ended_at)
      )
      RateCardUsageSegment.new(billing_segment:, fees:)
    end

    RateCardUsage.new(
      contract_rate_card:,
      obligation: Billing::Obligation.new(cycle:, segments: slices, billing_at: nil, terms: nil, billable_metric:),
      rate_phase: nil,
      segments: usage_segments,
      timestamp: now
    )
  end

  def open_fee(units, events_count: 1, amount_cents: 0)
    Fee.new(units:, events_count:, amount_cents:)
  end

  context "with a count on a product and its filters" do
    let(:opus) { create(:product_filter, organization:, product: llm_tokens) }
    let(:sonnet) { create(:product_filter, organization:, product: llm_tokens) }
    let(:opus_card) { card_of(llm_tokens, opus) }
    let(:sonnet_card) { card_of(llm_tokens, sonnet) }
    let(:alert) do
      create(
        :contract_usage_units_alert, :lifetime,
        organization:, contract_external_id: contract.external_id, product: llm_tokens, with_product_filters: true
      )
    end
    let(:january) { finalized }
    let(:february) { draft }
    let(:opus_january) { billed(opus_card, "2026-01-01", "2026-02-01", units: 300_000, invoice: january) }
    let(:rate_card_usages) do
      [
        open_read(opus_card, ["2026-03-01", "2026-04-01", [open_fee(100_000)]]),
        open_read(sonnet_card, ["2026-03-01", "2026-04-01", [open_fee(50_000)]])
      ]
    end

    before do
      opus_january
      billed(sonnet_card, "2026-01-01", "2026-02-01", units: 100_000, invoice: january)
      billed(opus_card, "2026-02-01", "2026-03-01", units: 300_000, invoice: february)
      billed(sonnet_card, "2026-02-01", "2026-03-01", units: 200_000, invoice: february)
    end

    it "adds the billed periods to the open one" do
      expect(result).to be_success
      # QA 1: January 400k (300k opus + 100k sonnet) + February 500k (300k + 200k) + March 150k so far (100k + 50k)
      expect(result.value).to eq(1_050_000)
    end

    context "when February's invoice is still generating" do
      let(:february) { create(:invoice, organization:, customer:, status: :generating) }

      it "counts its fees, which billing already committed" do
        expect(result.value).to eq(1_050_000)
      end
    end

    context "when February's invoice waits for its taxes" do
      let(:february) { create(:invoice, organization:, customer:, status: :pending) }

      it "counts its fees" do
        expect(result.value).to eq(1_050_000)
      end
    end

    context "when February's invoice is closed because it has a zero amount" do
      let(:february) { create(:invoice, organization:, customer:, status: :closed) }

      it "counts its fees" do
        expect(result.value).to eq(1_050_000)
      end
    end

    context "when February's invoice failed on its taxes" do
      let(:february) { create(:invoice, organization:, customer:, status: :failed, tax_status: :failed) }

      it "counts its fees, which a retry keeps" do
        expect(result.value).to eq(1_050_000)
      end
    end

    context "with fees that are not billed periods of the scope" do
      before do
        billed(card_of(llm_tokens, opus, on: create(:contract, organization:, customer:)), "2026-02-01", "2026-03-01", units: 1)
        other_organization = create(:organization)
        other_customer = create(:customer, organization: other_organization)
        other_contract = create(:contract, organization: other_organization, customer: other_customer, external_id: contract.external_id)
        other_card = create(:contract_rate_card, organization: other_organization, contract: other_contract)
        create(
          :product_fee,
          organization: other_organization, invoice: create(:invoice, organization: other_organization, customer: other_customer),
          subscription: nil, contract: other_contract, contract_rate_card: other_card,
          rate_card_rate: create(:rate_card_rate, organization: other_organization, rate_card: other_card.rate_card), units: 2
        )
        billed(opus_card, "2026-02-01", "2026-03-01", units: 4, invoice: create(:invoice, organization:, customer:, status: :voided))
        previous_customer = create(:customer, organization:)
        previous_contract = create(:contract, :terminated, organization:, customer: previous_customer, external_id: contract.external_id)
        billed(
          card_of(llm_tokens, opus, on: previous_contract), "2026-02-01", "2026-03-01",
          units: 8, invoice: create(:invoice, organization:, customer: previous_customer)
        )
        # Deleting a draft keeps its fees
        billed(opus_card, "2026-02-01", "2026-03-01", units: 16, invoice: create(:invoice, organization:, customer:, status: :deleted))
        billed(opus_card, "2026-01-01", "2026-02-01", units: 32, true_up_parent_fee: opus_january)
        billed(opus_card, "2026-02-01", "2026-03-01", units: 64, deleted_at: Time.current)
      end

      it "leaves out other external ids, customers and organizations, voided and deleted invoices, true-ups and deleted fees" do
        expect(result.value).to eq(1_050_000)
      end
    end

    context "when the alert watches one filter" do
      let(:alert) do
        create(
          :contract_usage_units_alert, :lifetime,
          organization:, contract_external_id: contract.external_id, product: llm_tokens, product_filter: opus
        )
      end

      it "counts that filter's cards" do
        # January 300k + February 300k + March 100k so far
        expect(result.value).to eq(700_000)
      end
    end

    context "when the alert watches the product without its filters" do
      let(:alert) do
        create(:contract_usage_units_alert, :lifetime, organization:, contract_external_id: contract.external_id, product: llm_tokens)
      end
      let(:rate_card_usages) { super() + [open_read(card, ["2026-03-01", "2026-04-01", [open_fee(10)]])] }

      before { billed(card, "2026-02-01", "2026-03-01", units: 20) }

      it "counts the product's own card" do
        # February 20 + March 10 so far
        expect(result.value).to eq(30)
      end
    end
  end

  context "with a count billed in advance" do
    let(:card) { card_of(llm_tokens, billing_timing: "advance") }
    let(:rate_card_usages) { [open_read(card, ["2026-03-01", "2026-04-01", [open_fee(1)]])] }

    before do
      paid_in_advance(card, "2026-01-05")
      paid_in_advance(card, "2026-01-20", invoice: finalized)
      paid_in_advance(card, "2026-02-14")
      paid_in_advance(card, "2026-03-05")
    end

    it "counts each event once" do
      # QA 10: 2 events in January + 1 in February + 1 so far in March, whose fee is in the open read already
      expect(result.value).to eq(4)
    end
  end

  context "with cards of different intervals" do
    let(:opus) { create(:product_filter, organization:, product: llm_tokens) }
    let(:sonnet) { create(:product_filter, organization:, product: llm_tokens) }
    let(:monthly_card) { card_of(llm_tokens, opus) }
    let(:yearly_card) do
      card_of(llm_tokens, sonnet, billing_timing: "advance").tap do |contract_rate_card|
        create(:rate_card_rate, organization:, rate_card: contract_rate_card.rate_card, billing_interval_unit: "year")
      end
    end
    let(:alert) do
      create(
        :contract_usage_units_alert, :lifetime,
        organization:, contract_external_id: contract.external_id, product: llm_tokens, with_product_filters: true
      )
    end
    let(:rate_card_usages) do
      [
        open_read(monthly_card, ["2026-03-01", "2026-04-01", [open_fee(100)]]),
        open_read(yearly_card, ["2026-01-01", "2027-01-01", [open_fee(3, events_count: 3)]])
      ]
    end

    before do
      billed(monthly_card, "2026-01-01", "2026-02-01", units: 300, invoice: finalized)
      billed(monthly_card, "2026-02-01", "2026-03-01", units: 300)
      paid_in_advance(yearly_card, "2026-01-20")
      paid_in_advance(yearly_card, "2026-02-14")
      paid_in_advance(yearly_card, "2026-03-05")
    end

    it "closes each card's periods at its own open window" do
      # Monthly opus: January 300 + February 300 billed + March 100 so far. Yearly sonnet: its window opened on
      # January 1, so its 3 fees paid in advance are in its open read of 3. One start for both would drop opus's
      # January and February (103) or count sonnet's fees twice (705).
      expect(result.value).to eq(300 + 300 + 100 + 3)
    end
  end

  context "when the contract replaced another one with the same external id" do
    let(:replaced) do
      create(:contract, :terminated, organization:, customer:, external_id: contract.external_id, started_at: Time.utc(2026, 1, 1))
    end
    let(:replaced_card) { card_of(llm_tokens, on: replaced) }
    let(:rate_card_usages) { [open_read(card, ["2026-03-01", "2026-04-01", [open_fee(150_000)]])] }

    before do
      billed(replaced_card, "2026-01-01", "2026-02-01", units: 400_000, invoice: finalized)
      billed(replaced_card, "2026-02-01", "2026-03-01", units: 500_000)
    end

    it "continues from the replaced contract's total" do
      # QA 12: January 400k + February 500k on the replaced contract + March 150k so far on the new one
      expect(result.value).to eq(1_050_000)
    end
  end

  context "when the contract replaced another one on the day its period opened" do
    let(:contract) do
      create(:contract, organization:, customer:, external_id: replaced.external_id, started_at: Time.utc(2026, 3, 1, 14))
    end
    let(:replaced) { create(:contract, :terminated, organization:, customer:, started_at: Time.utc(2026, 3, 1)) }
    let(:replaced_card) { card_of(llm_tokens, on: replaced) }
    let(:open_fees) { [open_fee(5)] }
    let(:rate_card_usages) { [open_read(card, ["2026-03-01", "2026-04-01", open_fees])] }

    it "adds the usage of the replaced contract" do
      billed(replaced_card, "2026-03-01", "2026-03-01 14:00", units: 10)

      expect(result.value).to eq(15)
    end

    it "counts once an event paid in advance on the replaced contract that the new one took over" do
      paid_in_advance(replaced_card, "2026-03-01 10:00")
      paid_in_advance(replaced_card, "2026-03-01 14:30")

      expect(result.value).to eq(1 + 5)
    end

    it "leaves out the events paid in advance on the contract itself" do
      paid_in_advance(card, "2026-03-01 15:00")

      expect(result.value).to eq(5)
    end

    context "with a latest" do
      let(:billable_metric) { create(:latest_billable_metric, organization:) }

      before { billed(replaced_card, "2026-03-01 10:00", "2026-03-01 14:00", units: 20) }

      it "takes the value of the new contract" do
        expect(result.value).to eq(5)
      end

      context "when the new contract has no event" do
        let(:open_fees) { [open_fee(0, events_count: 0)] }

        it "carries the value of the replaced contract" do
          expect(result.value).to eq(20)
        end
      end
    end
  end

  context "when both contracts of the day of a replacement are billed" do
    let(:contract) do
      create(:contract, organization:, customer:, external_id: replaced.external_id, started_at: Time.utc(2026, 2, 1, 14))
    end
    let(:replaced) { create(:contract, :terminated, organization:, customer:, started_at: Time.utc(2026, 2, 1)) }
    let(:replaced_card) { card_of(llm_tokens, on: replaced) }
    let(:rate_card_usages) { [open_read(card, ["2026-03-01", "2026-04-01", [open_fee(0, events_count: 0)]])] }

    before do
      billed(card, "2026-02-01", "2026-03-01", units: 30)
      billed(replaced_card, "2026-02-01", "2026-02-01 14:00", units: 40)
    end

    context "with a max" do
      let(:billable_metric) { create(:max_billable_metric, organization:) }

      it "reads each contract as its own period" do
        expect(result.value).to eq(40)
      end
    end

    context "with a latest" do
      let(:billable_metric) { create(:latest_billable_metric, organization:) }

      it "carries the last value of the contract that started last" do
        expect(result.value).to eq(30)
      end
    end
  end

  context "with a sum whose period netted negative" do
    let(:billable_metric) { create(:sum_billable_metric, organization:) }
    let(:rate_card_usages) { [open_read(card, ["2026-03-01", "2026-04-01", [open_fee(5)]])] }

    before do
      billed(card, "2026-01-01", "2026-02-01", units: 10, invoice: finalized)
      # Billing stores a negative period as 0
      billed(card, "2026-02-01", "2026-03-01", units: 0)
    end

    it "counts that period as 0" do
      # QA 13: 10 in January + 0 in February + 5 so far in March
      expect(result.value).to eq(15)
    end
  end

  context "with an amount alert on the whole contract" do
    let(:alert) do
      create(:contract_usage_amount_alert, :lifetime, organization:, contract_external_id: contract.external_id)
    end
    let(:video_minutes) { create(:product, organization:) }
    let(:platform) { create(:product, :fixed, organization:) }
    let(:rate_card_usages) { [open_read(card, ["2026-03-01", "2026-04-01", [open_fee(150_000, amount_cents: 150_00)]])] }

    before do
      billed(card, "2026-01-01", "2026-02-01", units: 400_000, amount_cents: 400_00, invoice: finalized)
      billed(card, "2026-02-01", "2026-03-01", units: 500_000, amount_cents: 500_00)
      billed(card_of(video_minutes), "2026-01-01", "2026-02-01", amount_cents: 75_00, invoice: finalized)
      billed(card_of(platform), "2026-02-01", "2026-03-01", amount_cents: 1_000_00)
    end

    it "adds the billed usage amounts to the open amount" do
      # QA 3: llm_tokens 400.00 + 500.00 billed, video_minutes 75.00 billed on a card no longer in force,
      # and llm_tokens 150.00 so far in March; the fixed platform fee is not usage
      expect(result.value).to eq(400_00 + 500_00 + 75_00 + 150_00)
    end

    context "when a closed period was billed in another currency" do
      before { billed(card_of(video_minutes), "2026-02-01", "2026-03-01", amount_cents: 10_00, amount_currency: "USD") }

      it "pauses the alert" do
        expect(result).to be_success
        expect(result.value).to be_nil
      end
    end
  end

  context "with a max" do
    let(:billable_metric) { create(:max_billable_metric, organization:) }
    let(:rate_card_usages) { [open_read(card, ["2026-03-01", "2026-04-01", [open_fee(90)]])] }

    before do
      billed(card, "2026-01-01", "2026-02-01", units: 80, invoice: finalized)
      billed(card, "2026-02-01", "2026-03-01", units: 120)
    end

    it "takes the highest period" do
      # QA 5: the highest of 80 in January, 120 in February and 90 so far in March
      expect(result.value).to eq(120)
    end

    context "when a period has two pricing groups" do
      before { billed(card, "2026-01-01", "2026-02-01", units: 70, invoice: finalized) }

      it "reads them as one period" do
        # January's two pricing groups, 80 + 70 = 150, above February's 120
        expect(result.value).to eq(150)
      end
    end

    context "when the open cycle has a rate change" do
      let(:rate_card_usages) do
        [open_read(card, ["2026-03-01", "2026-03-05", [open_fee(100)]], ["2026-03-05", "2026-04-01", [open_fee(130)]])]
      end

      it "reads the cycle's highest value once" do
        # The closing segment carries the cycle's highest value, 130, which is not added to the 100 before it
        expect(result.value).to eq(130)
      end
    end
  end

  context "with a latest" do
    let(:billable_metric) { create(:latest_billable_metric, organization:) }
    let(:rate_card_usages) { [open_read(card, ["2026-03-01", "2026-04-01", [open_fee(0, events_count: 0)]])] }

    before do
      billed(card, "2026-01-01", "2026-02-01", units: 20, events_count: 2, invoice: finalized)
      billed(card, "2026-01-01", "2026-02-01", units: 22, events_count: 1, invoice: finalized)
      billed(card, "2026-02-01", "2026-03-01", units: 0, events_count: 0)
    end

    it "carries the last value reported" do
      # QA 6: neither March nor February has an event, so January's last values carry: 20 + 22 for its two pricing groups
      expect(result.value).to eq(42)
    end

    context "when the open window has an event" do
      let(:rate_card_usages) { [open_read(card, ["2026-03-01", "2026-04-01", [open_fee(7)]])] }

      it "takes the open value" do
        expect(result.value).to eq(7)
      end
    end
  end

  context "with a recurring sum" do
    let(:billable_metric) { create(:sum_billable_metric, :recurring, organization:) }
    let(:rate_card_usages) { [open_read(card, ["2026-03-01", "2026-04-01", [open_fee(30)]])] }

    before do
      billed(card, "2026-01-01", "2026-02-01", units: 25, invoice: finalized)
      billed(card, "2026-02-01", "2026-03-01", units: 28)
    end

    it "keeps the open value, which carries the balance over" do
      # QA 7: 30 seats now, not 25 + 28 + 30
      expect(result.value).to eq(30)
    end
  end

  context "with a recurring weighted sum" do
    let(:billable_metric) { create(:weighted_sum_billable_metric, :recurring, organization:) }
    let(:rate_card_usages) { [open_read(card, ["2026-03-01", "2026-04-01", [open_fee(6)]])] }

    before do
      billed(card, "2026-01-01", "2026-02-01", units: 4, invoice: finalized)
      billed_by(card, "2026-01-01", "2026-02-01", cycle_duration_in_days: 31, invoice: finalized)
      billed(card, "2026-02-01", "2026-03-01", units: 6)
      billed_by(card, "2026-02-01", "2026-03-01", cycle_duration_in_days: 28)
    end

    it "weights each period by its days" do
      # QA 8: 6 GPUs now + (4 GPUs × 31 January days + 6 GPUs × 28 February days) ÷ 31 March days ≈ 15.42
      expect(result.value).to eq(BigDecimal(6 * 31 + 4 * 31 + 6 * 28) / 31)
    end
  end

  context "with a recurring weighted sum and a rate change in a closed cycle" do
    let(:now) { Time.utc(2026, 5, 10) }
    let(:billable_metric) { create(:weighted_sum_billable_metric, :recurring, organization:) }
    let(:rate_card_usages) { [open_read(card, ["2026-05-01", "2026-06-01", [open_fee(6)]])] }

    before do
      # 6 GPUs all April, its rate changed on April 11: billing divided both segments by the 30 days of the cycle
      billed(card, "2026-04-01", "2026-04-11", units: 2)
      billed(card, "2026-04-11", "2026-05-01", units: 4)
      billed_by(card, "2026-04-01", "2026-05-01", cycle_duration_in_days: 30)
    end

    it "weights the cycle by the days billing divided by" do
      # 6 GPUs now + (2 + 4) GPUs × 30 April days ÷ 31 May days; each fee's own days would give (2 × 10 + 4 × 20) ÷ 31
      expect(result.value).to eq(BigDecimal(6 * 31 + (2 + 4) * 30) / 31)
    end
  end

  context "with a weighted sum over a partly covered cycle" do
    let(:now) { Time.utc(2026, 5, 10) }
    let(:billable_metric) { create(:weighted_sum_billable_metric, organization:) }
    let(:rate_card_usages) { [open_read(card, ["2026-05-01", "2026-06-01", [open_fee(6)]])] }

    before do
      # 6 GPUs from April 11, when the contract started, with a rate change on April 21: billing divided both
      # segments by the 20 covered days, not by the cycle's 30
      billed(card, "2026-04-11", "2026-04-21", units: 3)
      billed(card, "2026-04-21", "2026-05-01", units: 3)
      billed_by(card, "2026-04-11", "2026-05-01", cycle_duration_in_days: 30)
    end

    it "weights the cycle by its covered days" do
      # 6 GPUs now + (3 + 3) GPUs × 20 covered April days ÷ 31 May days
      expect(result.value).to eq(BigDecimal(6 * 31 + (3 + 3) * 20) / 31)
    end

    context "when the contract ends early in the open cycle" do
      let(:now) { Time.utc(2026, 5, 3) }
      let(:rate_card_usages) { [open_read(card, ["2026-05-01", "2026-05-05", [open_fee(6)]])] }

      it "keeps the scale of a full period" do
        # (6 GPUs × 4 May days until the contract ends + (3 + 3) GPUs × 20 covered April days) ÷ 31 May days, not ÷ 4
        expect(result.value).to eq(BigDecimal(6 * 4 + (3 + 3) * 20) / 31)
      end
    end
  end

  context "with a weighted sum billed per segment" do
    let(:now) { Time.utc(2026, 5, 10) }
    let(:billable_metric) { create(:weighted_sum_billable_metric, organization:) }
    let(:card) do
      create(
        :contract_rate_card,
        organization:, contract:, billing_scope: :segment, rate_card: create(:rate_card, organization:, product: llm_tokens)
      )
    end
    let(:rate_card_usages) { [open_read(card, ["2026-05-01", "2026-06-01", [open_fee(6)]])] }

    before do
      # 6 GPUs all April, its rate changed on April 11: each segment is divided by its own days
      billed(card, "2026-04-01", "2026-04-11", units: 6)
      billed(card, "2026-04-11", "2026-05-01", units: 6)
      billed_by(card, "2026-04-01", "2026-05-01", cycle_duration_in_days: 30)
    end

    it "weights each segment by its own days" do
      # 6 GPUs now + (6 GPUs × 10 days + 6 GPUs × 20 days) ÷ 31 May days
      expect(result.value).to eq(BigDecimal(6 * 31 + 6 * 10 + 6 * 20) / 31)
    end

    context "when the open cycle has a rate change" do
      let(:now) { Time.utc(2026, 5, 30) }
      let(:rate_card_usages) { [open_read(card, ["2026-05-28", "2026-06-01", [open_fee(6)]], cycle_started_at: "2026-05-01")] }

      before { billed(card, "2026-05-01", "2026-05-28", units: 6) }

      it "weights the open segment by its own days too" do
        # (6 GPUs × 4 days open since May 28 + 6 GPUs × 27 May days billed + 6 GPUs × 30 April days) ÷ 31 May days
        expect(result.value).to eq(BigDecimal(6 * 4 + 6 * 27 + 6 * 30) / 31)
      end
    end
  end

  context "with a weighted sum on a filter with no card in force any more" do
    let(:billable_metric) { create(:weighted_sum_billable_metric, organization:) }
    let(:opus_card) { card_of(llm_tokens, create(:product_filter, organization:, product: llm_tokens)) }
    let(:sonnet_card) { card_of(llm_tokens, create(:product_filter, organization:, product: llm_tokens)) }
    let(:alert) do
      create(
        :contract_usage_units_alert, :lifetime,
        organization:, contract_external_id: contract.external_id, product: llm_tokens, with_product_filters: true
      )
    end
    let(:rate_card_usages) { [open_read(opus_card, ["2026-03-01", "2026-04-01", [open_fee(1)]])] }

    before do
      billed(opus_card, "2026-02-01", "2026-03-01", units: 4)
      billed(sonnet_card, "2026-02-01", "2026-03-01", units: 10)
    end

    it "keeps its billed periods, on the scale of another current card" do
      # (1 opus GPU × 31 March days + 4 opus GPUs × 28 February days + 10 sonnet GPUs × 28 February days) ÷ 31 March days
      expect(result.value).to be_within(1e-20).of(BigDecimal(1 * 31 + 4 * 28 + 10 * 28) / 31)
    end
  end

  context "with a unique count" do
    let(:billable_metric) { create(:unique_count_billable_metric, organization:) }
    let(:rate_card_usages) { [open_read(card, ["2026-03-01", "2026-04-01", [open_fee(10)]])] }

    it "has no value, as lifetime units on it are refused at creation" do
      expect(result).to be_success
      expect(result.value).to be_nil
    end
  end

  context "when no card of the product is in force" do
    before { billed(card, "2026-01-01", "2026-02-01", units: 10, invoice: finalized) }

    it "skips the alert" do
      expect(result).to be_success
      expect(result.value).to be_nil
    end
  end
end
