# frozen_string_literal: true

require "rails_helper"

RSpec.describe WalletStamps::RecomputeService do
  subject(:result) { described_class.call(customer:) }

  let(:organization) { create(:organization, clickhouse_events_store: true, feature_flags: ["top_prio_wallet_stamping"]) }
  let(:customer) { create(:customer, organization:) }
  let(:now) { Time.zone.parse("2026-12-05 10:00:00.789") }
  let(:effective_from) { Time.zone.parse("2026-12-05 10:02:00") }

  def create_wallet(code, **attrs)
    create(:wallet, customer:, organization:, code:, ongoing_balance_cents: 100, priority: 5, **attrs)
  end

  def stamps
    WalletStamp.where(customer_id: customer.id).order(:effective_from, :created_at)
  end

  around { |example| travel_to(now) { example.run } }

  context "when the flag is off" do
    let(:organization) { create(:organization) }

    before { create_wallet("wallet_a") }

    it "writes nothing" do
      expect { result }.not_to change(WalletStamp, :count)
      expect(result).to be_success
    end
  end

  context "when the flag is turned off after the organization was loaded" do
    before { create_wallet("wallet_a") }

    it "writes nothing" do
      customer.organization
      Organization.where(id: organization.id).update_all(feature_flags: []) # rubocop:disable Rails/SkipsModelValidations

      expect { result }.not_to change(WalletStamp, :count)
    end
  end

  context "with the flag on" do
    it "appends a row for the top wallet, effective in two minutes without sub-second part" do
      create_wallet("wallet_a")

      expect { result }.to change(stamps, :count).from(0).to(1)

      stamp = stamps.sole
      expect(stamp).to have_attributes(
        organization_id: organization.id,
        customer_id: customer.id,
        wallet_code: "wallet_a",
        effective_from:
      )
      expect(stamp.effective_from.usec).to eq(0)
      expect(result.wallet_stamp).to eq(stamp)
    end

    ["0", "-30", "2m", "", "abc"].each do |value|
      it "falls back to 120 seconds when the delay is #{value.inspect}" do
        create_wallet("wallet_a")
        allow(ENV).to receive(:fetch).and_call_original
        allow(ENV).to receive(:fetch).with("LAGO_WALLET_STAMP_DELAY_SECONDS", 120).and_return(value)

        result

        expect(stamps.sole.effective_from).to eq(effective_from)
      end
    end

    it "reads the delay from the environment" do
      create_wallet("wallet_a")
      allow(ENV).to receive(:fetch).and_call_original
      allow(ENV).to receive(:fetch).with("LAGO_WALLET_STAMP_DELAY_SECONDS", 120).and_return("30")

      result

      expect(stamps.sole.effective_from).to eq(Time.zone.parse("2026-12-05 10:00:30"))
    end

    it "appends nothing when the row valid at now + delay already has the top wallet's code" do
      create_wallet("wallet_a")
      create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_a", effective_from: now - 1.hour)

      expect { result }.not_to change(WalletStamp, :count)
    end

    it "appends a nil row when the top wallet is gone and the row valid at now + delay has a code" do
      create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_a", effective_from: now - 1.hour)

      expect { result }.to change(stamps, :count).from(1).to(2)
      expect(stamps.last).to have_attributes(wallet_code: nil, effective_from:)
    end

    it "appends nothing and writes no nil row when a missing row already means nil" do
      create_wallet("wallet_a", ongoing_balance_cents: 0)

      expect { result }.not_to change(WalletStamp, :count)
    end

    it "reads the stamps once when the latest row is not after now + delay and has the top wallet's code" do
      create_wallet("wallet_a")
      create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_a", effective_from: now - 1.hour)

      queries = capture_sql { result }.grep(/FROM "wallet_stamps"/)

      expect(queries.count).to eq(1)
    end

    it "does not read the pending dates when the latest row is not after now + delay" do
      create_wallet("wallet_b")
      create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_a", effective_from: now - 1.hour)

      queries = capture_sql { result }.grep(/SELECT DISTINCT.*FROM "wallet_stamps"/)

      expect(queries).to be_empty
      expect(stamps.last).to have_attributes(wallet_code: "wallet_b", effective_from:)
    end

    it "ignores a row that only becomes valid after now + delay" do
      create_wallet("wallet_b")
      create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_a", effective_from: now - 1.hour)
      create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_b", effective_from: effective_from + 1.hour)

      expect { result }.to change(stamps, :count).from(2).to(3)
      expect(stamps.find_by(effective_from:).wallet_code).to eq("wallet_b")
    end

    it "treats a row dated exactly now + delay as already valid" do
      create_wallet("wallet_b")
      create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_a", effective_from: now - 1.hour)
      create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_b", effective_from:, created_at: now - 1.minute)

      expect { result }.not_to change(WalletStamp, :count)
    end

    it "appends when the row dated exactly now + delay has another code than the top wallet" do
      create_wallet("wallet_b")
      create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_b", effective_from: now - 1.hour, created_at: now - 2.hours)
      create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_a", effective_from:, created_at: now - 1.minute)

      expect { result }.to change(stamps, :count).from(2).to(3)

      valid_at_effective_from = stamps.where(effective_from: ..effective_from).reorder(effective_from: :desc, created_at: :desc, id: :desc).first
      expect(valid_at_effective_from.wallet_code).to eq("wallet_b")
    end

    it "compares with the row valid at now + delay, not the one valid now, when a row falls between them" do
      create_wallet("wallet_b")
      create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_a", effective_from: now - 1.hour)
      create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_b", effective_from: now + 1.minute, created_at: now - 1.minute)

      expect { result }.not_to change(WalletStamp, :count)
    end

    it "appends when the row between now and now + delay has another code than the top wallet" do
      create_wallet("wallet_b")
      create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_b", effective_from: now - 1.hour)
      create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_a", effective_from: now + 1.minute, created_at: now - 1.minute)

      expect { result }.to change(stamps, :count).by(1)
      expect(stamps.last).to have_attributes(wallet_code: "wallet_b", effective_from:)
    end

    context "when a pending row is dated after now + delay" do
      before do
        create(:wallet_stamp, customer:, organization:, wallet_code: nil, effective_from: now - 1.hour, created_at: now - 2.hours)
        create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_a", effective_from: effective_from + 1.hour, created_at: now - 1.minute)
      end

      it "makes the top wallet the one a reader gets once the pending row takes effect" do
        create_wallet("wallet_b")

        result

        winner = WalletStamp.where(customer_id: customer.id, effective_from: ..(effective_from + 1.hour)).order(effective_from: :desc, created_at: :desc, id: :desc).first
        expect(winner.wallet_code).to eq("wallet_b")
        expect(stamps.count).to eq(4)
      end

      it "appends nothing more when the pending row already has the top wallet's code" do
        create_wallet("wallet_a")

        expect { result }.to change(stamps, :count).by(1)
        expect(stamps.pluck(:wallet_code)).to eq([nil, "wallet_a", "wallet_a"])
      end
    end

    context "when several pending rows are dated after now + delay" do
      before do
        create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_c", effective_from: effective_from + 30.seconds, created_at: now - 2.minutes)
        create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_b", effective_from: effective_from + 60.seconds, created_at: now - 1.minute)
        create_wallet("wallet_a")
      end

      it "gives a reader the top wallet at every pending date" do
        result

        [0, 30, 60, 90].each do |offset|
          at = effective_from + offset.seconds
          winner = WalletStamp.where(customer_id: customer.id, effective_from: ..at).order(effective_from: :desc, created_at: :desc, id: :desc).first
          expect(winner.wallet_code).to eq("wallet_a"), "expected wallet_a at +#{offset}s, got #{winner.wallet_code}"
        end
      end

      it "appends one row per pending date whose code differs" do
        expect { result }.to change(stamps, :count).by(3)
      end
    end

    it "does not need an active subscription" do
      create_wallet("wallet_a")

      expect(customer.active_subscriptions).to be_empty
      expect { result }.to change(stamps, :count).by(1)
    end

    it "stamps another customer's wallets separately" do
      create_wallet("wallet_a")
      other = create(:customer, organization:)
      create(:wallet, customer: other, organization:, code: "wallet_x", ongoing_balance_cents: 100)

      result

      expect(stamps.pluck(:wallet_code)).to eq(["wallet_a"])
      expect(WalletStamp.where(customer_id: other.id)).to be_empty
    end

    describe "top wallet" do
      it "is the first wallet in application order" do
        create_wallet("wallet_late", priority: 7)
        create_wallet("wallet_first", priority: 2)
        create_wallet("wallet_mid", priority: 4)

        result

        expect(stamps.sole.wallet_code).to eq("wallet_first")
      end

      it "skips a wallet without credit even when it is first in order" do
        create_wallet("wallet_empty", priority: 1, ongoing_balance_cents: 0)
        create_wallet("wallet_b")

        result

        expect(stamps.sole.wallet_code).to eq("wallet_b")
      end

      it "skips a wallet whose ongoing balance is negative" do
        create_wallet("wallet_negative", priority: 1, ongoing_balance_cents: -10)
        create_wallet("wallet_b")

        result

        expect(stamps.sole.wallet_code).to eq("wallet_b")
      end

      it "skips a wallet limited to fee types even when it is first in order with credit" do
        create_wallet("wallet_limited", priority: 1, allowed_fee_types: ["subscription"])
        create_wallet("wallet_a")

        result

        expect(stamps.sole.wallet_code).to eq("wallet_a")
      end

      it "skips a wallet limited to billable metrics" do
        limited = create_wallet("wallet_targeted", priority: 1)
        create(:wallet_target, wallet: limited, organization:, billable_metric: create(:billable_metric, organization:))
        create_wallet("wallet_a")

        result

        expect(stamps.sole.wallet_code).to eq("wallet_a")
      end

      it "skips a wallet without a code" do
        create_wallet(nil, priority: 1)
        create_wallet("wallet_a")

        result

        expect(stamps.sole.wallet_code).to eq("wallet_a")
      end

      it "skips a terminated wallet" do
        create_wallet("wallet_gone", priority: 1, status: :terminated, terminated_at: 1.day.ago)
        create_wallet("wallet_a")

        result

        expect(stamps.sole.wallet_code).to eq("wallet_a")
      end

      it "skips a wallet reserved for its expiration invoice" do
        reserved = create_wallet("wallet_expired", priority: 1, expiration_at: 1.hour.ago)
        create(:applied_wallet_expiration, wallet: reserved)
        create_wallet("wallet_a")

        result

        expect(stamps.sole.wallet_code).to eq("wallet_a")
      end

      it "is nil when every wallet is limited, codeless or empty" do
        create_wallet("wallet_limited", priority: 1, allowed_fee_types: ["charge"])
        create_wallet(nil, priority: 2)
        create_wallet("wallet_empty", priority: 3, ongoing_balance_cents: 0)

        expect { result }.not_to change(WalletStamp, :count)
      end

      it "reads the persisted wallet, not a loaded association" do
        wallet = create_wallet("wallet_a")
        customer.wallets.load
        Wallet.where(id: wallet.id).update_all(ongoing_balance_cents: 0) # rubocop:disable Rails/SkipsModelValidations

        expect { result }.not_to change(WalletStamp, :count)
      end
    end

    describe "rows with the same effective_from" do
      let(:current_valid_from) { now - 1.hour }

      before { create_wallet("wallet_b") }

      it "resolves to the later created_at" do
        create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_b", effective_from: current_valid_from, created_at: now - 30.minutes)
        create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_a", effective_from: current_valid_from, created_at: now - 50.minutes)

        expect { result }.not_to change(WalletStamp, :count)
      end

      it "resolves to the greater id when created_at is equal, whatever index the planner reads" do
        ActiveRecord::Base.connection.execute("SET LOCAL enable_indexscan = off")
        ActiveRecord::Base.connection.execute("SET LOCAL enable_bitmapscan = off")
        created_at = now - 30.minutes
        create(:wallet_stamp, id: "00000000-0000-4000-8000-000000000001", customer:, organization:, wallet_code: "wallet_a", effective_from: current_valid_from, created_at:)
        create(:wallet_stamp, id: "00000000-0000-4000-8000-000000000002", customer:, organization:, wallet_code: "wallet_b", effective_from: current_valid_from, created_at:)

        expect { result }.not_to change(WalletStamp, :count)
      end

      it "appends when the winner differs from the top wallet" do
        create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_b", effective_from: current_valid_from, created_at: now - 50.minutes)
        create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_a", effective_from: current_valid_from, created_at: now - 30.minutes)

        expect { result }.to change(stamps, :count).from(2).to(3)
      end
    end

    describe "transaction" do
      before { create_wallet("wallet_a") }

      it "leaves no row when the surrounding transaction rolls back" do
        ActiveRecord::Base.transaction(requires_new: true) do
          described_class.call(customer:)
          expect(stamps.count).to eq(1)
          raise ActiveRecord::Rollback
        end

        expect(stamps).to be_empty
      end
    end

    describe "concurrency", transaction: false do
      let(:locked) { Queue.new }
      let(:release) { Queue.new }
      let!(:wallet_a) { create_wallet("wallet_a", priority: 1) }

      before { create_wallet("wallet_b", priority: 2) }

      after { release << -> {} }

      it "waits for the lock and stamps the wallet state committed under it" do
        holder = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            Customers::LockService.call!(customer:, scope: :wallet_stamp) do
              locked << true
              release.pop.call
            end
          end
        end
        locked.pop

        recomputer = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            described_class.call!(customer: Customer.find(customer.id))
          end
        end
        expect(recomputer.join(0.5)).to be_nil

        release << -> { Wallet.where(id: wallet_a.id).update_all(ongoing_balance_cents: 0) } # rubocop:disable Rails/SkipsModelValidations
        holder.join
        recomputer.value

        expect(stamps.pluck(:wallet_code)).to eq(["wallet_b"])
      end
    end
  end

  describe "after_flag_on" do
    subject(:result) { described_class.call(customer:, after_flag_on: true) }

    before { create_wallet("wallet_a") }

    it "appends the code at now + D although an older row already carries it" do
      create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_a", effective_from: Time.zone.parse("2026-12-05 09:00:00"))

      expect { result }.to change(stamps, :count).from(1).to(2)
      expect(stamps.last).to have_attributes(wallet_code: "wallet_a", effective_from:)
    end

    it "appends nothing the second time" do
      described_class.call!(customer:, after_flag_on: true)

      expect { result }.not_to change(WalletStamp, :count)
    end

    it "keeps the dedupe of the refresh path" do
      create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_a", effective_from: Time.zone.parse("2026-12-05 09:00:00"))

      expect { described_class.call!(customer:) }.not_to change(WalletStamp, :count)
    end
  end
end
