# frozen_string_literal: true

require "rails_helper"

RSpec.describe WalletStamps::StopService do
  subject(:result) { described_class.call(customer:, effective_from: flipped_at) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:now) { Time.zone.parse("2026-12-05 10:05:00") }
  let(:flipped_at) { Time.zone.parse("2026-12-05 10:00:00.789") }
  let(:long_ago) { Time.zone.parse("2026-12-01 00:00:00") }

  def stamps
    WalletStamp.where(customer_id: customer.id).order(:effective_from, :created_at, :id)
  end

  def stamp_rows
    stamps.pluck(:wallet_code, :effective_from)
  end

  def create_stamp(code, effective_from, created_at: long_ago, stamped_customer: customer)
    create(
      :wallet_stamp,
      customer: stamped_customer,
      organization:,
      wallet_code: code,
      effective_from: Time.zone.parse(effective_from),
      created_at:
    )
  end

  around { |example| travel_to(now) { example.run } }

  context "when the row valid at the flip carries a code" do
    before { create_stamp("wallet_a", "2026-12-05 09:00:00") }

    it "appends a nil row at the flip time, to the millisecond, although the job runs minutes later" do
      expect { result }.to change(stamps, :count).from(1).to(2)

      stamp = stamps.last
      expect(stamp).to have_attributes(
        organization_id: organization.id,
        customer_id: customer.id,
        wallet_code: nil,
        effective_from: flipped_at
      )
      expect(stamp.effective_from.usec).to eq(789_000)
      expect(result).to be_success
    end

    it "appends nothing the second time" do
      described_class.call!(customer:, effective_from: flipped_at)

      expect { described_class.call!(customer:, effective_from: flipped_at) }.not_to change(WalletStamp, :count)
    end

    it "dates the row now when no flip time is given" do
      described_class.call!(customer:)

      expect(stamps.last).to have_attributes(wallet_code: nil, effective_from: now)
    end

    context "when the flag is on again by the time it runs" do
      let(:organization) { create(:organization, clickhouse_events_store: true, feature_flags: ["top_prio_wallet_stamping"]) }

      it "still records the off window" do
        expect { result }.to change(stamps, :count).by(1)
        expect(stamps.last).to have_attributes(wallet_code: nil, effective_from: flipped_at)
      end
    end
  end

  context "when the row valid at the flip is already nil" do
    before do
      create_stamp("wallet_a", "2026-12-05 08:00:00")
      create_stamp(nil, "2026-12-05 09:00:00")
    end

    it "appends nothing" do
      expect { result }.not_to change(WalletStamp, :count)
    end
  end

  context "when the customer has no row" do
    it "appends nothing" do
      expect { result }.not_to change(WalletStamp, :count)
    end
  end

  context "when a row created before the flip is pending after it" do
    before do
      create_stamp("wallet_a", "2026-12-05 09:00:00")
      create_stamp("wallet_b", "2026-12-05 10:01:00", created_at: Time.zone.parse("2026-12-05 09:59:00"))
    end

    it "appends nil at the flip and at the pending time so the pending row cannot stamp later" do
      result

      expect(stamp_rows).to eq([
        ["wallet_a", Time.zone.parse("2026-12-05 09:00:00")],
        [nil, flipped_at],
        ["wallet_b", Time.zone.parse("2026-12-05 10:01:00")],
        [nil, Time.zone.parse("2026-12-05 10:01:00")]
      ])
      expect(stamps.last.wallet_code).to be_nil
    end
  end

  context "when the only row is still pending at the flip" do
    before { create_stamp("wallet_a", "2026-12-05 10:01:00", created_at: Time.zone.parse("2026-12-05 09:59:00")) }

    it "appends nil at the pending time and nothing at the flip" do
      result

      expect(stamp_rows).to eq([
        ["wallet_a", Time.zone.parse("2026-12-05 10:01:00")],
        [nil, Time.zone.parse("2026-12-05 10:01:00")]
      ])
    end
  end

  context "when a pending row is already nil" do
    before do
      create_stamp("wallet_a", "2026-12-05 09:00:00")
      create_stamp(nil, "2026-12-05 10:01:00", created_at: Time.zone.parse("2026-12-05 09:59:00"))
    end

    it "appends nil at the flip only" do
      expect { result }.to change(stamps, :count).by(1)
      expect(stamps.pluck(:wallet_code, :effective_from)).to include([nil, flipped_at])
    end
  end

  context "when a row created after the flip is pending" do
    before do
      create_stamp("wallet_a", "2026-12-05 09:00:00")
      create_stamp("wallet_a", "2026-12-05 10:02:00", created_at: Time.zone.parse("2026-12-05 10:00:30"))
    end

    it "does not override it" do
      result

      expect(stamp_rows).to eq([
        ["wallet_a", Time.zone.parse("2026-12-05 09:00:00")],
        [nil, flipped_at],
        ["wallet_a", Time.zone.parse("2026-12-05 10:02:00")]
      ])
    end
  end

  context "when a row created before the flip and one created after it share a pending time" do
    before do
      create_stamp("wallet_a", "2026-12-05 09:00:00")
      create_stamp("wallet_b", "2026-12-05 10:02:00", created_at: Time.zone.parse("2026-12-05 09:59:00"))
      create_stamp("wallet_c", "2026-12-05 10:02:00", created_at: Time.zone.parse("2026-12-05 10:00:30"))
    end

    it "leaves the newer row valid at that time" do
      result

      expect(stamps.where(effective_from: Time.zone.parse("2026-12-05 10:02:00")).pluck(:wallet_code)).to eq(%w[wallet_b wallet_c])
    end
  end

  it "does not touch another customer's rows" do
    other = create(:customer, organization:)
    create_stamp("wallet_a", "2026-12-05 09:00:00", stamped_customer: other)

    expect { result }.not_to change { WalletStamp.where(customer_id: other.id).count }
  end

  describe "with a quick off and on while the first row is still pending" do
    let(:organization) { create(:organization, clickhouse_events_store: true, feature_flags: ["top_prio_wallet_stamping"]) }
    let(:off_at) { Time.current - 30.seconds }
    let(:on_at) { Time.current - 5.seconds }

    before do
      create(:wallet, customer:, organization:, code: "wallet_a", ongoing_balance_cents: 100, priority: 5)
      create_stamp("wallet_a", (Time.current + 60.seconds).strftime("%Y-%m-%d %H:%M:%S"), created_at: off_at - 30.seconds)
    end

    def valid_code_at(time)
      stamps.where(effective_from: ..time).reorder(effective_from: :desc, created_at: :desc, id: :desc).pick(:wallet_code)
    end

    it "leaves the code valid at now + D after the re-enable and then the stop" do
      WalletStamps::RecomputeService.call!(customer:, after_flag_on: true, flipped_at: on_at)
      described_class.call!(customer:, effective_from: off_at)

      expect(valid_code_at(Time.current + 120.seconds)).to eq("wallet_a")
    end

    it "leaves the same code after the stop and then the re-enable" do
      described_class.call!(customer:, effective_from: off_at)
      WalletStamps::RecomputeService.call!(customer:, after_flag_on: true, flipped_at: on_at)

      expect(valid_code_at(Time.current + 120.seconds)).to eq("wallet_a")
    end
  end

  describe "with a re-enable before the stop job ran" do
    let(:organization) { create(:organization, clickhouse_events_store: true, feature_flags: ["top_prio_wallet_stamping"]) }
    let(:flipped_at) { Time.current - 10.minutes }

    before do
      create(:wallet, customer:, organization:, code: "wallet_a", ongoing_balance_cents: 100, priority: 5)
      create_stamp("wallet_a", "2026-12-01 00:00:00")
    end

    def stop
      described_class.call!(customer:, effective_from: flipped_at)
    end

    def re_enable
      WalletStamps::RecomputeService.call!(customer:, after_flag_on: true)
    end

    def history
      stamps.map { [it.wallet_code, it.effective_from] }
    end

    it "ends with the code from the flip when the stop job runs first" do
      stop
      re_enable

      expect(history).to eq([
        ["wallet_a", long_ago],
        [nil, flipped_at.floor(3)],
        ["wallet_a", (Time.current + 120.seconds).change(usec: 0)]
      ])
    end

    it "ends the same way when the stop job runs after the re-enable recompute" do
      re_enable
      stop

      expect(history).to eq([
        ["wallet_a", long_ago],
        [nil, flipped_at.floor(3)],
        ["wallet_a", (Time.current + 120.seconds).change(usec: 0)]
      ])
    end
  end
end
