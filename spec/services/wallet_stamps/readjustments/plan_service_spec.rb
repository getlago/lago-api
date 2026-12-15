# frozen_string_literal: true

require "rails_helper"

RSpec.describe WalletStamps::Readjustments::PlanService, :premium, cache: :memory do
  subject(:result) { described_class.call!(customer:, watermark:, amounts:) }

  let(:organization) { create(:organization, clickhouse_events_store: true, premium_integrations: ["events_targeting_wallets"], feature_flags: ["top_prio_wallet_stamping"]) }
  let(:customer) { create(:customer, organization:) }
  let(:billable_metric) { create(:sum_billable_metric, organization:, code: "tokens", field_name: "tokens") }
  let(:plan) { create(:plan, organization:, amount_currency: "USD", amount_cents: 0) }
  let(:subscription) { create(:subscription, organization:, customer:, plan:, external_id: "ovf_s1", started_at: Time.zone.parse("2026-11-01")) }
  let(:charge) { create(:standard_charge, organization:, plan:, billable_metric:, accepts_target_wallet: true, properties: {amount: "1"}) }
  let(:watermark) { nil }
  let(:amounts) { customer.wallets.active.in_application_order.index_with(&:ongoing_billable_metric_amounts) }
  let(:period_dates) { Subscriptions::DatesService.new_instance(subscription, Time.current, current_usage: true) }
  let(:period_start) { period_dates.charges_from_datetime.iso8601 }
  let(:rows) { [] }
  let(:base_time) { Time.zone.parse("2026-12-14 10:00:00") }
  let(:reader_result) { WalletStamps::Readjustments::EventsReader::Result.new.tap { it.rows = rows } }

  around { |example| travel_to(Time.zone.parse("2026-12-14 12:00:00")) { example.run } }

  before do
    charge
    allow(WalletStamps::Readjustments::EventsReader).to receive(:call!).and_return(reader_result)
  end

  def create_wallet(code, priority, split = {})
    amounts = split.empty? ? {} : {subscription.id => {period_start => split.transform_keys { "#{billable_metric.id}/#{it}" }}}

    create(:wallet, customer:, organization:, code:, priority:, ongoing_billable_metric_amounts: amounts)
  end

  def allocate(fees, wallets, progressive_billing_fees: [])
    Wallets::Balance::AllocateOngoingUsageByWalletsService.call!(
      customer:,
      wallets:,
      current_usage_fees: fees,
      draft_invoices_fees: [],
      progressive_billing_fees:,
      pay_in_advance_fees: [],
      with_billable_metric_amounts: true
    ).billable_metric_amounts
  end

  def usage_fee(fee_charge, cents, taxes_cents: 0)
    create(
      :charge_fee,
      charge: fee_charge,
      subscription:,
      organization:,
      invoice: create(:invoice, customer:, organization:),
      amount_cents: cents,
      taxes_amount_cents: taxes_cents,
      amount_currency: "USD",
      grouped_by: {"target_wallet_code" => "wallet_a"},
      properties: {"charges_from_datetime" => period_dates.charges_from_datetime.iso8601, "charges_to_datetime" => period_dates.charges_to_datetime.iso8601}
    )
  end

  def real_wallet(code, priority, balance_cents)
    create(:wallet, customer:, organization:, code:, priority:, currency: "USD", balance_cents:, ongoing_balance_cents: balance_cents, credits_balance: balance_cents / 100.0, credits_ongoing_balance: balance_cents / 100.0)
  end

  def move_split_to_period(period)
    Wallet.find_each do |wallet|
      wallet.update!(ongoing_billable_metric_amounts: {subscription.id => {period => wallet.ongoing_billable_metric_amounts.dig(subscription.id, period_start)}})
    end
  end

  def row(transaction_id, seconds, value: 1, code: "wallet_a", bucket: 0, enriched_at: base_time)
    WalletStamps::Readjustments::EventsReader::Row.new(
      transaction_id:, timestamp: base_time + seconds, value: BigDecimal(value.to_s), wallet_code: code, price_bucket: bucket, enriched_at:
    )
  end

  def events(prefix, count, **)
    (1..count).map { row("#{prefix}-#{it}", it, **) }
  end

  def moves
    result.moves.map { [it.transaction_id, it.from_code, it.to_code, it.kind] }
  end

  context "with A 10 and B 100 and 15 events of 1 token at 1 stamped A" do
    let(:rows) { events("e", 15) }

    before do
      create_wallet("wallet_a", 1, "wallet_a" => 1000)
      create_wallet("wallet_b", 2, "wallet_a" => 500)
    end

    it "moves events 11 to 15 to B, in timestamp order" do
      expect(moves).to eq((11..15).map { ["e-#{it}", "wallet_a", "wallet_b", :move] })
    end

    context "when the events were enriched at different times" do
      let(:rows) { (1..15).map { row("e-#{it}", it, enriched_at: base_time + it.seconds) } }

      it "gives each move the time its original was enriched, which a writer checks against the ingestion cut" do
        expect(result.moves.map { [it.transaction_id, it.enriched_at] }).to eq((11..15).map { ["e-#{it}", base_time + it.seconds] })
      end
    end

    it "reads the metric's events of the open period with no cut when the watermark is nil" do
      described_class.call!(customer:, watermark: nil, amounts:)

      expect(WalletStamps::Readjustments::EventsReader).to have_received(:call!).with(
        hash_including(
          organization_id: organization.id,
          code: "tokens",
          external_subscription_id: "ovf_s1",
          wallet_codes: ["wallet_a"],
          from: period_dates.charges_from_datetime,
          to: period_dates.charges_to_datetime,
          watermark: nil
        )
      )
    end

    it "cannot be asked for without the refresh it follows" do
      expect { described_class.call!(customer:) }.to raise_error(ArgumentError, /watermark|amounts/)
    end

    it "does not read the marker, which only says what a run planned against" do
      WalletStamps::Readjustments::Marker.write(customer, overflow: {})

      described_class.call!(customer:, watermark: nil, amounts:)

      expect(WalletStamps::Readjustments::EventsReader).to have_received(:call!).with(hash_including(watermark: nil))
    end

    context "with the split of a refresh given" do
      let(:amounts) do
        wallet_split = ->(cents) { {subscription.id => {period_start => {"#{billable_metric.id}/wallet_a" => cents}}} }

        {Wallet.find_by!(code: "wallet_a") => wallet_split.call(1000), Wallet.find_by!(code: "wallet_b") => wallet_split.call(200)}
      end

      it "plans against it, not against the stored split" do
        expect(moves).to eq((11..12).map { ["e-#{it}", "wallet_a", "wallet_b", :move] })
      end
    end

    context "with a watermark given" do
      let(:watermark) { base_time + 1.minute }

      it "reads only up to it" do
        result

        expect(WalletStamps::Readjustments::EventsReader).to have_received(:call!).with(hash_including(watermark:))
      end
    end

    it "gives each move what a writer needs: where the event is, its value and its cost" do
      move = result.moves.first

      expect(move).to have_attributes(
        transaction_id: "e-11",
        from_code: "wallet_a",
        to_code: "wallet_b",
        original_code: "wallet_a",
        overflow_key: [subscription.id, period_start, billable_metric.id, "wallet_a"],
        kind: :move,
        draft_invoice_id: nil,
        charge_filter_id: nil,
        subscription_id: subscription.id,
        period_start:,
        billable_metric_id: billable_metric.id,
        charge_id: charge.id,
        value: BigDecimal("1"),
        cost_cents: BigDecimal("100")
      )
    end

    it "logs the plan once per key" do
      allow(Rails.logger).to receive(:info)

      result

      expect(Rails.logger).to have_received(:info).with(
        a_string_including("share=1000 kept=10 moving=5", "code=wallet_a", "targets=wallet_b")
      ).once
    end

    it "takes no lock, so a refresh of the customer during the walk cannot fail on one" do
      allow(Customers::LockService).to receive(:call!).and_call_original

      result

      expect(Customers::LockService).not_to have_received(:call!)
    end

    it "writes nothing" do
      expect { result }.not_to change { [WalletStamp.count, Wallet.pluck(:updated_at)] }
    end

    context "when the earlier moves are already in the events" do
      let(:rows) do
        events("e", 10) + (11..15).flat_map do |i|
          [
            row("e-#{i}", i),
            row("e-#{i}-wallet-readjustment-reversal", i, value: -1),
            row("e-#{i}-wallet-readjustment-replacement", i, code: "wallet_b")
          ]
        end
      end

      before do
        WalletStamps::Readjustments::Marker.clear(customer)
        Wallet.find_by!(code: "wallet_a").update!(ongoing_billable_metric_amounts: {})
        Wallet.find_by!(code: "wallet_b").update!(ongoing_billable_metric_amounts: {subscription.id => {period_start => {"#{billable_metric.id}/wallet_b" => 500}}})
        Wallet.find_by!(code: "wallet_a").update!(ongoing_billable_metric_amounts: {subscription.id => {period_start => {"#{billable_metric.id}/wallet_a" => 1000}}})
      end

      it "plans nothing" do
        expect(moves).to eq([])
      end
    end

    context "when the earlier moves are stored but the split still shows the overflow" do
      let(:rows) do
        events("e", 10) + (11..15).flat_map do |i|
          [
            row("e-#{i}", i),
            row("e-#{i}-wallet-readjustment-reversal", i, value: -1),
            row("e-#{i}-wallet-readjustment-replacement", i, code: "wallet_b")
          ]
        end
      end

      it "counts the originals that have a reversal as netted and plans nothing" do
        expect(moves).to eq([])
      end
    end

    context "when a client re-sent a moved original with another value" do
      let(:rows) do
        events("e", 10) + [
          row("e-11", 11, value: 3),
          row("e-11-wallet-readjustment-reversal", 11, value: -1),
          row("e-11-wallet-readjustment-replacement", 11, code: "wallet_b")
        ]
      end

      it "plans a repair of the pair, and nothing else" do
        expect(moves).to eq([["e-11", "wallet_a", "wallet_b", :repair]])
        expect(result.moves.sole).to have_attributes(value: BigDecimal("3"), cost_cents: BigDecimal("300"), original_code: "wallet_a")
      end
    end

    context "when a client re-sent a moved original with the same value under another code" do
      let(:rows) do
        events("e", 10) + [
          row("e-11", 11, code: "wallet_c"),
          row("e-11-wallet-readjustment-reversal", 11, value: -1),
          row("e-11-wallet-readjustment-replacement", 11, code: "wallet_b")
        ]
      end

      it "plans a repair of the pair: the reversal nets the total but not the wallet's split" do
        expect(moves).to eq([["e-11", "wallet_c", "wallet_b", :repair]])
        expect(result.moves.sole.original_code).to eq("wallet_c")
      end

      it "gives the repair an overflow key the writer can hand back, though the original's code is not one" do
        overflow = WalletStamps::Readjustments::DetectService.call!(wallets: customer.wallets.active.in_application_order.to_a, amounts:).overflow

        expect(overflow.keys).to include(result.moves.sole.overflow_key)
      end
    end
  end

  context "when the subscription started at a fractional second, so its first period does" do
    let(:subscription) { create(:subscription, organization:, customer:, plan:, external_id: "ovf_s1", started_at: Time.zone.parse("2026-12-03 10:00:00.123456")) }
    let(:rows) { events("e", 15) }

    before do
      create_wallet("wallet_a", 1, "wallet_a" => 1000)
      create_wallet("wallet_b", 2, "wallet_a" => 500)
    end

    it "gives the exact bounds of the period on every move, beside the split's key truncated to the second" do
      expect(period_dates.charges_from_datetime.usec).to eq(123_456)
      expect(result.moves.size).to eq(5)

      result.moves.each do |move|
        expect(move.charges_from_datetime).to eq(period_dates.charges_from_datetime)
        expect(move.charges_to_datetime).to eq(period_dates.charges_to_datetime)
        expect(move.charges_from_datetime.usec).to eq(123_456)
        expect(move.period_start).to eq("2026-12-03T10:00:00Z")
      end
    end
  end

  context "when a late event is dated before the first one" do
    let(:rows) { [row("late-0", 0)] + events("e", 10) }

    before do
      create_wallet("wallet_a", 1, "wallet_a" => 1000)
      create_wallet("wallet_b", 2, "wallet_a" => 100)
    end

    it "moves the event now past the share, event 10" do
      expect(moves).to eq([["e-10", "wallet_a", "wallet_b", :move]])
    end
  end

  context "with two events at the same instant" do
    let(:rows) { [row("e-b", 1), row("e-a", 1)] }

    before do
      create_wallet("wallet_a", 1, "wallet_a" => 100)
      create_wallet("wallet_b", 2, "wallet_a" => 100)
    end

    it "cuts them by transaction id" do
      expect(moves.map(&:first)).to eq(["e-b"])
    end
  end

  context "when the share ends inside an event" do
    let(:rows) { events("b", 4, value: 4) }

    before do
      create_wallet("wallet_a", 1, "wallet_a" => 1000)
      create_wallet("wallet_b", 2, "wallet_a" => 600)
    end

    it "keeps the boundary event with the wallet" do
      expect(moves).to eq([["b-4", "wallet_a", "wallet_b", :move]])
    end
  end

  context "when the share is zero" do
    let(:rows) { events("e", 3) }

    before do
      create_wallet("wallet_a", 1)
      create_wallet("wallet_b", 2, "wallet_a" => 300)
    end

    it "moves every event" do
      expect(moves.map(&:first)).to eq(%w[e-1 e-2 e-3])
    end
  end

  context "with a negative event past the cut" do
    let(:rows) { events("e", 12) + [row("neg", 13, value: -1)] }

    before do
      create_wallet("wallet_a", 1, "wallet_a" => 1000)
      create_wallet("wallet_b", 2, "wallet_a" => 100)
    end

    it "keeps it on the stamped wallet and moves only what B covers, as the allocator splits 11 net units" do
      expect(moves.map(&:first)).to eq(%w[e-11])
    end
  end

  context "when the boundary event overshoots the share and a credit follows" do
    let(:rows) { [row("o-1", 1, value: 8), row("o-2", 2, value: 8), row("neg", 3, value: -3)] }

    before do
      create_wallet("wallet_a", 1, "wallet_a" => 1000)
      create_wallet("wallet_b", 2, "wallet_a" => 300)
    end

    it "moves nothing: the credit stays, so B's cover is never taken from the wrong side" do
      expect(moves).to eq([])
    end
  end

  context "with an event of no value past the cut" do
    let(:rows) { events("e", 11) + [row("zero", 12, value: 0)] + [row("e-12", 13)] }

    before do
      create_wallet("wallet_a", 1, "wallet_a" => 1000)
      create_wallet("wallet_b", 2, "wallet_a" => 200)
    end

    it "keeps it on the stamped wallet" do
      expect(moves.map(&:first)).to eq(%w[e-11 e-12])
    end
  end

  context "when A 10, B 3 and C 100 and 15 events stamped A" do
    let(:rows) { events("g", 15) }

    before do
      create_wallet("wallet_a", 1, "wallet_a" => 1000)
      create_wallet("wallet_b", 2, "wallet_a" => 300)
      create_wallet("wallet_c", 3, "wallet_a" => 200)
    end

    it "moves 11 to 13 to B and 14 to 15 to C, none from B to C" do
      expect(moves).to eq(
        (11..13).map { ["g-#{it}", "wallet_a", "wallet_b", :move] } + (14..15).map { ["g-#{it}", "wallet_a", "wallet_c", :move] }
      )
    end
  end

  context "when no wallet after A covers the rest" do
    let(:rows) { events("g", 15) }

    before do
      create_wallet("wallet_a", 1, "wallet_a" => 1000)
      create_wallet("wallet_b", 2, "wallet_a" => 300)
    end

    it "moves 11 to 13 and leaves 14 and 15 on A" do
      expect(moves.map(&:first)).to eq(%w[g-11 g-12 g-13])
    end
  end

  context "when a replacement under B is no longer paid by B" do
    let(:rows) do
      events("e", 10) + (11..13).flat_map do |i|
        [row("e-#{i}", i), row("e-#{i}-wallet-readjustment-reversal", i, value: -1), row("e-#{i}-wallet-readjustment-replacement", i, code: "wallet_b")]
      end
    end

    before do
      create_wallet("wallet_a", 1, "wallet_a" => 1000)
      create_wallet("wallet_b", 2, "wallet_b" => 100)
      create_wallet("wallet_c", 3, "wallet_b" => 200)
    end

    it "rewrites the replacements past B's share to C, and never plans a move back to A" do
      expect(moves).to eq([["e-12", "wallet_b", "wallet_c", :rewrite], ["e-13", "wallet_b", "wallet_c", :rewrite]])
      expect(result.moves.map(&:original_code)).to eq(%w[wallet_a wallet_a])
    end
  end

  context "when only wallets before the stamped one could pay" do
    let(:rows) { events("k", 5, code: "wallet_b") }

    before do
      create_wallet("wallet_a", 1, "wallet_b" => 300)
      create_wallet("wallet_b", 2, "wallet_b" => 200)
    end

    it "plans no move" do
      expect(moves).to eq([])
    end
  end

  context "when a reversal has no replacement" do
    let(:rows) do
      events("e", 10) + [row("e-11", 11), row("e-11-wallet-readjustment-reversal", 11, value: -1)] + (12..15).map { row("e-#{it}", it) }
    end

    before do
      create_wallet("wallet_a", 1, "wallet_a" => 1000)
      create_wallet("wallet_b", 2, "wallet_a" => 500)
      allow(Rails.logger).to receive(:warn)
    end

    it "logs it for the writer's ledger and plans no move for that id, the others moving as usual" do
      expect(moves).to eq((12..15).map { ["e-#{it}", "wallet_a", "wallet_b", :move] })
      expect(Rails.logger).to have_received(:warn).with(a_string_including("replacement missing", "transaction_id=e-11", "writer's ledger"))
    end
  end

  context "when a replacement has no reversal" do
    let(:rows) { events("e", 10) + [row("e-11", 11), row("e-11-wallet-readjustment-replacement", 11, code: "wallet_b")] }

    before do
      create_wallet("wallet_a", 1, "wallet_a" => 1000)
      create_wallet("wallet_b", 2, "wallet_a" => 500)
      allow(Rails.logger).to receive(:warn)
    end

    it "walks the event as unmoved, and logs it for the writer's ledger, naming the missing reversal" do
      expect(moves).to eq([["e-11", "wallet_a", "wallet_b", :move]])
      expect(Rails.logger).to have_received(:warn).with(a_string_including("reversal missing", "transaction_id=e-11", "writer's ledger"))
    end
  end

  context "with a charge filter priced apart" do
    let(:rows) { [row("m-1", 1, bucket: 1), row("m-2", 2), row("m-3", 3, bucket: 1)] }

    let(:charge_filter) { create(:charge_filter, charge:, properties: {amount: "5"}) }

    before do
      filter = create(:billable_metric_filter, billable_metric:, key: "model", values: %w[pro])
      create(:charge_filter_value, charge_filter:, billable_metric_filter: filter, values: %w[pro])
      create_wallet("wallet_a", 1, "wallet_a" => 600)
      create_wallet("wallet_b", 2, "wallet_a" => 600)
    end

    it "prices the matching events with the filter's amount" do
      expect(moves.map(&:first)).to eq(%w[m-3])
    end

    it "carries the filter the event was priced with" do
      expect(result.moves.sole.charge_filter_id).to eq(charge_filter.id)
    end
  end

  context "when the payer's last cent is used by an event" do
    let(:rows) { events("e", 13) }

    before do
      create_wallet("wallet_a", 1, "wallet_a" => 1000)
      create_wallet("wallet_b", 2, "wallet_a" => 150)
    end

    it "gives that event to the payer and leaves the next one where it is" do
      expect(moves.map(&:first)).to eq(%w[e-11 e-12])
      expect(result.moves.map(&:cost_cents)).to eq([BigDecimal("100"), BigDecimal("100")])
    end
  end

  context "with two metrics stamped wallet_a, split as the allocator splits them" do
    let(:second_metric) { create(:sum_billable_metric, organization:, code: "images", field_name: "images") }
    let(:second_charge) { create(:standard_charge, organization:, plan:, billable_metric: second_metric, accepts_target_wallet: true, properties: {amount: "1"}) }
    let(:rows) { events("e", 12) }
    let(:second_rows) { (1..11).map { row("i-#{it}", it) } }
    let(:amounts) do
      wallets = [real_wallet("wallet_a", 1, 1000), real_wallet("wallet_b", 2, 100_000)]

      allocate([usage_fee(charge, 1200), usage_fee(second_charge, 1100)], wallets)
    end

    before do
      second_charge
      allow(WalletStamps::Readjustments::EventsReader).to receive(:call!) do |code:, **|
        WalletStamps::Readjustments::EventsReader::Result.new.tap { it.rows = (code == "tokens") ? rows : second_rows }
      end
    end

    it "walks each metric with its own events and its own share" do
      expect(amounts.values.map { it.dig(subscription.id, period_start)&.transform_values(&:to_i) }).to eq(
        [
          {"#{billable_metric.id}/wallet_a" => 1000},
          {"#{billable_metric.id}/wallet_a" => 200, "#{second_metric.id}/wallet_a" => 1100}
        ]
      )
      expect(result.moves.map { [it.billable_metric_id == billable_metric.id, it.transaction_id] }).to match_array(
        [[true, "e-11"], [true, "e-12"]] + (1..11).map { [false, "i-#{it}"] }
      )
    end

    it "reads each metric once" do
      result

      expect(WalletStamps::Readjustments::EventsReader).to have_received(:call!).twice
    end

    it "looks the period up once for both metrics" do
      allow(WalletStamps::Readjustments::Guard).to receive(:period_check).and_call_original

      result

      expect(WalletStamps::Readjustments::Guard).to have_received(:period_check).once
    end
  end

  context "with a usage taxed at 20 percent, as the allocator splits it without the tax" do
    let(:rows) { events("e", 15) }
    let(:amounts) { allocate([usage_fee(charge, 1500, taxes_cents: 300)], [real_wallet("wallet_a", 1, 1000), real_wallet("wallet_b", 2, 100_000)]) }

    it "walks the pre-tax cost against the tax-exclusive share, so events 10 to 15 move" do
      expect(amounts.values.map { it.dig(subscription.id, period_start)&.values&.map(&:to_i) }).to eq([[833], [667]])
      expect(moves).to eq((10..15).map { ["e-#{it}", "wallet_a", "wallet_b", :move] })
    end
  end

  context "when a repaired pair is also past its new wallet's share" do
    let(:rows) do
      events("e", 10) + [
        row("e-11", 11, value: 3),
        row("e-11-wallet-readjustment-reversal", 11, value: -1),
        row("e-11-wallet-readjustment-replacement", 11, code: "wallet_b")
      ]
    end

    before do
      create_wallet("wallet_a", 1, "wallet_a" => 1000)
      create_wallet("wallet_b", 2, "wallet_b" => 0)
      create_wallet("wallet_c", 3, "wallet_b" => 300)
    end

    it "plans one move of it that keeps the repair: the stale reversal is still there to re-produce with the replacement" do
      expect(moves).to eq([["e-11", "wallet_b", "wallet_c", :rewrite_repair]])
      expect(result.moves.sole).to have_attributes(value: BigDecimal("3"), cost_cents: BigDecimal("300"), from_code: "wallet_b", original_code: "wallet_a")
    end

    context "when the pair only moves on, with its reversal still the exact negation" do
      let(:rows) do
        events("e", 10) + [
          row("e-11", 11, value: 3),
          row("e-11-wallet-readjustment-reversal", 11, value: -3),
          row("e-11-wallet-readjustment-replacement", 11, value: 3, code: "wallet_b")
        ]
      end

      it "plans a plain rewrite" do
        expect(moves).to eq([["e-11", "wallet_b", "wallet_c", :rewrite]])
        expect(result.moves.sole.original_code).to eq("wallet_a")
      end
    end
  end

  context "with two charge filters" do
    let(:rows) { [row("m-1", 1, bucket: 1), row("m-2", 2, bucket: 2)] }

    before do
      %w[pro basic].each_with_index do |model, index|
        filter = create(:billable_metric_filter, billable_metric:, key: "model#{index}", values: [model])
        charge_filter = create(:charge_filter, charge:, properties: {amount: (5 + index).to_s})
        create(:charge_filter_value, charge_filter:, billable_metric_filter: filter, values: [model])
      end
      create_wallet("wallet_a", 1, "wallet_a" => 100)
      create_wallet("wallet_b", 2, "wallet_a" => 1000)
    end

    it "loads the values of the filters once for all of them" do
      queries = []
      callback = ->(*, payload) { queries << payload[:sql] if payload[:sql].include?('FROM "charge_filter_values"') }

      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { result }

      expect(queries.size).to eq(1)
    end
  end

  context "when a progressive billing invoice of the period exists" do
    let(:rows) { events("e", 15) }
    let(:invoice_status) { :finalized }
    let(:invoice) { create(:invoice, invoice_status, customer:, organization:, invoice_type: :progressive_billing) }

    before do
      Invoices::CreateInvoiceSubscriptionService.call!(
        invoice:,
        subscriptions: [subscription],
        timestamp: base_time.to_i,
        invoicing_reason: :progressive_billing
      )
      create_wallet("wallet_a", 1, "wallet_a" => 1000)
      create_wallet("wallet_b", 2, "wallet_a" => 500)
      allow(Rails.logger).to receive(:info)
    end

    it "is bound to the whole period, as a real progressive invoice is, which is why the period is skipped" do
      invoice_subscription = invoice.invoice_subscriptions.sole

      expect(invoice_subscription.charges_from_datetime).to eq(period_dates.charges_from_datetime)
      expect(invoice_subscription.charges_to_datetime).to be_within(1.second).of(period_dates.charges_to_datetime)
    end

    it "skips the period and logs it, whatever the share after the invoice is" do
      expect(moves).to eq([])
      expect(result.skipped).to include(hash_including(reason: :progressive_invoice_in_period, invoice_id: invoice.id))
      expect(Rails.logger).to have_received(:info).with(a_string_including("skipped reason=progressive_invoice_in_period", "invoice_id=#{invoice.id}", "charge_id=#{charge.id}"))
      expect(WalletStamps::Readjustments::EventsReader).not_to have_received(:call!)
    end

    context "when the invoice failed" do
      let(:invoice_status) { :failed }

      it "skips the period too, since the allocator nets failed progressive invoices as well" do
        expect(moves).to eq([])
        expect(result.skipped).to include(hash_including(reason: :progressive_invoice_in_period))
      end
    end

    context "when the invoice is a draft" do
      let(:invoice_status) { :draft }

      it "plans the period" do
        expect(moves).to eq((11..15).map { ["e-#{it}", "wallet_a", "wallet_b", :move] })
      end
    end

    context "when the invoice is voided" do
      let(:invoice_status) { :voided }

      it "plans the period" do
        expect(moves.size).to eq(5)
      end
    end

    context "when the invoice is a wallet expiration one without fees to read the cut from" do
      let(:invoice) { create(:invoice, :finalized, customer:, organization:, invoice_type: :progressive_billing, progressive_billing_trigger: :wallet_expiration) }

      it "skips the period, as nothing proves what it billed" do
        expect(result.skipped).to include(hash_including(reason: :billed_set_not_provable, invoice_id: invoice.id))
      end
    end
  end

  context "when a wallet expiration invoice of the period exists" do
    let(:cut_time) { base_time + 5.seconds }
    let(:ingestion_time) { base_time + 1.minute }
    let(:rows) { (6..15).map { row("e-#{it}", it) } }
    let(:billed_units) { 5 }
    let(:billed_sums) { [BigDecimal(5)] }
    let(:billed_group) { {price_bucket: 0, wallet_code: "wallet_a", time_cut: cut_time, ingestion_cut: ingestion_time} }
    let(:wallet_a) { real_wallet("wallet_a", 1, 500) }
    let(:wallet_b) { real_wallet("wallet_b", 2, 10_000) }
    let(:amounts) do
      expiration_fees = Fee.charge.joins(:invoice).merge(Invoice.progressive_billing).to_a
      allocate([usage_fee(charge, 1500)], [wallet_a, wallet_b], progressive_billing_fees: expiration_fees)
    end

    def expiration_invoice(cut: cut_time, ingested: ingestion_time, units: billed_units, created_at: Time.current, status: :finalized)
      invoice = create(:invoice, status, customer:, organization:, invoice_type: :progressive_billing, progressive_billing_trigger: :wallet_expiration, created_at:)
      Invoices::CreateInvoiceSubscriptionService.call!(invoice:, subscriptions: [subscription], timestamp: base_time.to_i, invoicing_reason: :progressive_billing)
      create(
        :charge_fee,
        invoice:, subscription:, charge:, units:, organization:, amount_currency: "USD", amount_cents: units * 100,
        grouped_by: {"target_wallet_code" => "wallet_a"},
        properties: {"charges_to_datetime" => cut.iso8601(3), "timestamp" => ingested.iso8601(3)}
      )
      invoice
    end

    def pay(wallet, invoice, amount)
      create(:wallet_transaction, wallet:, organization:, invoice:, transaction_type: :outbound, status: :settled, amount:, credit_amount: amount)
    end

    before do
      allow(Rails.logger).to receive(:info)
      allow(WalletStamps::Readjustments::BilledUnitsReader).to receive(:call!) do
        WalletStamps::Readjustments::BilledUnitsReader::Result.new.tap { it.sums = billed_sums }
      end
    end

    context "with one invoice cut at T, 5 events before it and 10 after, A paying the 5 it billed" do
      before { pay(wallet_a, expiration_invoice, 5) }

      it "moves only the last 5: A kept 5 credits for the usage after T, and the billed ones are not read" do
        expect(moves).to eq((11..15).map { ["e-#{it}", "wallet_a", "wallet_b", :move] })
        expect(WalletStamps::Readjustments::EventsReader).to have_received(:call!).with(hash_including(billed: [billed_group]))
      end

      it "proves the billed set against the units of the fee before reading" do
        result

        expect(WalletStamps::Readjustments::BilledUnitsReader).to have_received(:call!).with(hash_including(billed: [billed_group], code: "tokens"))
      end

      it "gives A a split net of what it paid: 500 for the 10 events after T" do
        expect(amounts.transform_keys(&:code).transform_values { it.dig(subscription.id, period_start, "#{billable_metric.id}/wallet_a") }).to eq("wallet_a" => 500, "wallet_b" => 1000)
      end
    end

    context "when the invoice failed, so no credit was applied yet" do
      let(:wallet_a) { real_wallet("wallet_a", 1, 1000) }

      before { expiration_invoice(status: :failed) }

      it "starts at what the billed events cost, which A still has to cover" do
        expect(moves).to eq((11..15).map { ["e-#{it}", "wallet_a", "wallet_b", :move] })
      end
    end

    context "when A also paid for another wallet's fee on the invoice, so it paid more than its own billed events cost" do
      let(:wallet_a) { real_wallet("wallet_a", 1, 500) }

      before { pay(wallet_a, expiration_invoice, 8) }

      it "does not start below zero: the credits it still has all go to the usage after T" do
        expect(moves).to eq((11..15).map { ["e-#{it}", "wallet_a", "wallet_b", :move] })
      end
    end

    context "with two invoices, the later one cut after the first" do
      let(:later_cut) { base_time + 8.seconds }
      let(:billed_group) { {price_bucket: 0, wallet_code: "wallet_a", time_cut: later_cut, ingestion_cut: ingestion_time} }
      let(:billed_units) { 8 }
      let(:billed_sums) { [BigDecimal(8)] }

      before do
        expiration_invoice(cut: cut_time, units: 5, created_at: 2.hours.ago)
        expiration_invoice(cut: later_cut, units: 8, created_at: 1.hour.ago)
      end

      it "takes the later cut" do
        result

        expect(WalletStamps::Readjustments::EventsReader).to have_received(:call!).with(hash_including(billed: [billed_group]))
      end
    end

    context "with two invoices, the one cut later created first" do
      let(:later_cut) { base_time + 8.seconds }
      let(:billed_group) { {price_bucket: 0, wallet_code: "wallet_a", time_cut: later_cut, ingestion_cut: ingestion_time} }
      let(:billed_units) { 8 }
      let(:billed_sums) { [BigDecimal(8)] }

      before do
        expiration_invoice(cut: later_cut, units: 8, created_at: 2.hours.ago)
        expiration_invoice(cut: cut_time, units: 5, created_at: 1.hour.ago)
      end

      it "takes the later cut, not the later invoice" do
        result

        expect(WalletStamps::Readjustments::EventsReader).to have_received(:call!).with(hash_including(billed: [billed_group]))
      end
    end

    context "when the billed set does not add up to the units of the fee" do
      let(:billed_sums) { [BigDecimal(4)] }

      before { expiration_invoice }

      it "skips the period and logs it, reading no event" do
        expect(moves).to eq([])
        expect(result.skipped).to include(hash_including(reason: :billed_units_mismatch, charge_id: charge.id))
        expect(Rails.logger).to have_received(:info).with(a_string_including("skipped reason=billed_units_mismatch", "charge_id=#{charge.id}"))
        expect(WalletStamps::Readjustments::EventsReader).not_to have_received(:call!)
      end
    end

    context "when a fee names a charge filter the charge no longer has" do
      let(:lost_filter) { create(:charge_filter, charge:, properties: {amount: "2"}) }

      before do
        invoice = expiration_invoice
        invoice.fees.sole.update!(charge_filter: lost_filter)
        lost_filter.discard!
      end

      it "skips the period as not provable, reading nothing" do
        expect(moves).to eq([])
        expect(result.skipped).to include(hash_including(reason: :billed_set_not_provable, charge_id: charge.id))
        expect(WalletStamps::Readjustments::BilledUnitsReader).not_to have_received(:call!)
        expect(WalletStamps::Readjustments::EventsReader).not_to have_received(:call!)
      end
    end

    context "when a usage threshold invoice is also there" do
      before do
        expiration_invoice
        threshold = create(:invoice, :finalized, customer:, organization:, invoice_type: :progressive_billing)
        Invoices::CreateInvoiceSubscriptionService.call!(invoice: threshold, subscriptions: [subscription], timestamp: base_time.to_i, invoicing_reason: :progressive_billing)
      end

      it "skips the period" do
        expect(result.skipped).to include(hash_including(reason: :progressive_invoice_in_period))
      end
    end
  end

  context "with two codes in one group, C paying B's key and B paying A's" do
    let(:key_a) { [subscription.id, period_start, billable_metric.id, "wallet_a"] }
    let(:key_b) { [subscription.id, period_start, billable_metric.id, "wallet_b"] }
    let(:rows) { events("e", 12) + (1..3).map { row("k-#{it}", it, code: "wallet_b") } }

    before do
      create_wallet("wallet_a", 1, "wallet_a" => 1000)
      create_wallet("wallet_b", 2, "wallet_a" => 200, "wallet_b" => 100)
      create_wallet("wallet_c", 3, "wallet_b" => 200)
    end

    it "gives each move the key of the code it was walked for" do
      expect(result.moves.to_h { [it.transaction_id, it.overflow_key] }).to eq("e-11" => key_a, "e-12" => key_a, "k-2" => key_b, "k-3" => key_b)
    end
  end

  context "when a transaction id has two originals" do
    let(:rows) { events("e", 10) + [row("e-11", 11), row("e-11", 12)] }

    before do
      create_wallet("wallet_a", 1, "wallet_a" => 1000)
      create_wallet("wallet_b", 2, "wallet_a" => 500)
      allow(Rails.logger).to receive(:warn)
    end

    it "walks the first and logs it, so a wrong walk is visible" do
      result

      expect(Rails.logger).to have_received(:warn).with(a_string_including("duplicate transaction id", "transaction_id=e-11", "rows=2"))
    end
  end

  describe "guards" do
    let(:rows) { events("e", 15) }

    before do
      create_wallet("wallet_a", 1, "wallet_a" => 1000)
      create_wallet("wallet_b", 2, "wallet_a" => 500)
      allow(Rails.logger).to receive(:info)
    end

    def expect_skipped(reason, **context)
      expect(result.moves).to eq([])
      expect(result.skipped).to include(hash_including(reason:, **context))
      expect(Rails.logger).to have_received(:info).with(a_string_including("skipped reason=#{reason}"))
      expect(WalletStamps::Readjustments::EventsReader).not_to have_received(:call!)
    end

    context "with a recurring metric" do
      let(:billable_metric) { create(:sum_billable_metric, :recurring, organization:, code: "tokens", field_name: "tokens") }

      it { expect_skipped(:metric_not_supported, billable_metric_id: billable_metric.id, charge_id: charge.id) }
    end

    context "with a metric that is not a sum" do
      let(:billable_metric) { create(:max_billable_metric, organization:, code: "tokens", field_name: "tokens") }

      it { expect_skipped(:metric_not_supported, charge_id: charge.id) }
    end

    context "with a pay in advance charge" do
      let(:charge) { create(:standard_charge, organization:, plan:, billable_metric:, accepts_target_wallet: true, pay_in_advance: true, invoiceable: true, properties: {amount: "1"}) }

      it { expect_skipped(:charge_not_supported, charge_id: charge.id) }
    end

    context "with a charge that is not standard" do
      let(:charge) { create(:graduated_charge, organization:, plan:, billable_metric:, accepts_target_wallet: true) }

      it { expect_skipped(:charge_not_supported, charge_id: charge.id) }
    end

    context "with two charges on the metric" do
      before { create(:standard_charge, organization:, plan:, billable_metric:, properties: {amount: "2"}) }

      it { expect_skipped(:several_charges_on_metric, billable_metric_id: billable_metric.id, charge_id: charge.id) }
    end

    context "with a pricing unit" do
      before { create(:applied_pricing_unit, pricing_unitable: charge, organization:) }

      it { expect_skipped(:charge_not_supported, charge_id: charge.id) }
    end

    context "with a metric rounded to whole units" do
      before { billable_metric.update!(rounding_function: "round", rounding_precision: 0) }

      it { expect_skipped(:metric_not_supported, charge_id: charge.id) }
    end

    context "with another active subscription" do
      before do
        create(:subscription, organization:, customer:, plan: create(:plan, organization:), started_at: Time.zone.parse("2026-11-01"))
        subscription
      end

      it "skips the customer, naming the subscription, the metric and the charge" do
        expect_skipped(:several_subscriptions, subscription_id: subscription.id, billable_metric_id: billable_metric.id, charge_id: charge.id)
      end
    end

    context "with an active coupon applied to the customer and the period open" do
      before { create(:applied_coupon, customer:, coupon: create(:coupon, organization:), organization:) }

      it { expect_skipped(:active_coupon_in_open_period) }
    end

    context "when the period is not open and has no draft invoice" do
      before { move_split_to_period("2026-10-01T00:00:00Z") }

      it "skips it with a line naming the period" do
        subscription

        expect_skipped(:period_not_open, period_start: "2026-10-01T00:00:00Z", charge_id: charge.id)
      end
    end

    context "when the period is a draft whose invoice has coupons" do
      before do
        invoice = create(:invoice, :draft, customer:, organization:, coupons_amount_cents: 100)
        create(:invoice_subscription, invoice:, subscription:, organization:, charges_from_datetime: Time.zone.parse("2026-10-01"), charges_to_datetime: Time.zone.parse("2026-10-31 23:59:59"))
        move_split_to_period("2026-10-01T00:00:00Z")
      end

      it { expect_skipped(:draft_with_coupons, charge_id: charge.id) }
    end
  end

  context "when the organization lacks the flag" do
    let(:organization) { create(:organization, clickhouse_events_store: true, premium_integrations: ["events_targeting_wallets"]) }

    before { create_wallet("wallet_a", 1, "wallet_a" => 1000) }

    it "plans nothing" do
      expect(result.moves).to eq([])
    end
  end

  context "when the split holds the draft of a terminated subscription" do
    let(:old_subscription) do
      create(:subscription, :terminated, organization:, customer:, plan:, external_id: "ovf_old", started_at: Time.zone.parse("2026-09-01"), terminated_at: Time.zone.parse("2026-11-01"))
    end
    let(:old_period) { "2026-10-01T00:00:00Z" }
    let(:rows) { events("e", 15) }

    before do
      subscription
      invoice = create(:invoice, :draft, customer:, organization:)
      create(:invoice_subscription, invoice:, subscription: old_subscription, organization:, charges_from_datetime: Time.zone.parse("2026-10-01"), charges_to_datetime: Time.zone.parse("2026-10-31 23:59:59.999999"))
      create(:wallet, customer:, organization:, code: "wallet_a", priority: 1, ongoing_billable_metric_amounts: {old_subscription.id => {old_period => {"#{billable_metric.id}/wallet_a" => 1000}}})
      create(:wallet, customer:, organization:, code: "wallet_b", priority: 2, ongoing_billable_metric_amounts: {old_subscription.id => {old_period => {"#{billable_metric.id}/wallet_a" => 500}}})
    end

    it "plans it with that subscription's own events, not the active one's" do
      expect(moves).to eq((11..15).map { ["e-#{it}", "wallet_a", "wallet_b", :move] })
      expect(WalletStamps::Readjustments::EventsReader).to have_received(:call!).with(hash_including(external_subscription_id: "ovf_old"))
      expect(result.moves.map(&:subscription_id).uniq).to eq([old_subscription.id])
    end

    it "carries the draft's own bounds and its invoice id, for a writer that has to tell the period is a draft" do
      draft = InvoiceSubscription.find_by!(subscription: old_subscription)

      expect(result.moves.map { [it.charges_from_datetime, it.charges_to_datetime, it.draft_invoice_id] }.uniq).to eq(
        [[Time.zone.parse("2026-10-01"), Time.zone.parse("2026-10-31 23:59:59.999999"), draft.invoice_id]]
      )
    end
  end

  context "when the split names a subscription of another customer" do
    let(:rows) { events("e", 15) }

    before do
      subscription
      create(:wallet, customer:, organization:, code: "wallet_a", priority: 1, ongoing_billable_metric_amounts: {"gone" => {period_start => {"#{billable_metric.id}/wallet_a" => 1000}}})
      create(:wallet, customer:, organization:, code: "wallet_b", priority: 2, ongoing_billable_metric_amounts: {"gone" => {period_start => {"#{billable_metric.id}/wallet_a" => 500}}})
      allow(Rails.logger).to receive(:info)
    end

    it "skips it with a line naming the subscription" do
      expect(moves).to eq([])
      expect(result.skipped).to include(hash_including(reason: :subscription_not_found, subscription_id: "gone"))
      expect(Rails.logger).to have_received(:info).with(a_string_including("skipped reason=subscription_not_found", "subscription_id=gone"))
    end
  end

  context "when a stamped code is carried by no wallet" do
    let(:rows) { events("e", 15, code: "ghost") }

    before do
      create_wallet("wallet_a", 1, "ghost" => 1000)
      create_wallet("wallet_b", 2, "ghost" => 500)
    end

    it "plans nothing" do
      expect(moves).to eq([])
    end
  end
end
