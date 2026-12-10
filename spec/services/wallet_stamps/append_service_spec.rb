# frozen_string_literal: true

require "rails_helper"

RSpec.describe WalletStamps::AppendService do
  subject(:result) { described_class.call(customer:, wallet_code:, effective_from:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:wallet_code) { "wallet_a" }
  let(:effective_from) { Time.zone.parse("2026-12-05 10:02:00") }

  def stamps
    WalletStamp.where(customer_id: customer.id).order(:effective_from, :created_at)
  end

  it "appends a row without checking the feature flag" do
    expect { result }.to change(stamps, :count).from(0).to(1)

    expect(result.wallet_stamp).to have_attributes(
      organization_id: organization.id,
      customer_id: customer.id,
      wallet_code: "wallet_a",
      effective_from:
    )
  end

  it "stamps created_at with the database clock, not the application clock" do
    real_now = Time.now.utc

    stamp = travel_to(real_now - 1.day) { described_class.call(customer:, wallet_code:, effective_from:).wallet_stamp }

    expect(stamp.created_at).to be_within(1.minute).of(real_now)
    expect(stamp.reload.created_at).to be_within(1.minute).of(real_now)
  end

  it "orders two rows appended in a row by their creation" do
    first = described_class.call!(customer:, wallet_code: "wallet_a", effective_from:).wallet_stamp
    second = described_class.call!(customer:, wallet_code: "wallet_b", effective_from:).wallet_stamp

    expect(second.created_at).to be > first.created_at
  end

  it "floors effective_from to the millisecond" do
    result = described_class.call(customer:, wallet_code:, effective_from: Time.zone.parse("2026-12-05 10:02:00.123456"))

    expect(result.wallet_stamp.reload.effective_from.strftime("%H:%M:%S.%6N")).to eq("10:02:00.123000")
  end

  it "appends nothing when the row valid at effective_from has the same code" do
    create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_a", effective_from: effective_from - 1.hour)

    expect { result }.not_to change(WalletStamp, :count)
    expect(result.wallet_stamp).to be_nil
  end

  it "appends a nil row when the valid row has a code" do
    create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_a", effective_from: effective_from - 1.hour)

    expect { described_class.call(customer:, wallet_code: nil, effective_from:) }.to change(stamps, :count).by(1)
    expect(stamps.last.wallet_code).to be_nil
  end

  it "appends nothing for a nil code when no row exists" do
    expect { described_class.call(customer:, wallet_code: nil, effective_from:) }.not_to change(WalletStamp, :count)
  end

  it "compares with the row valid at the given effective_from, ignoring later rows" do
    create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_a", effective_from: effective_from - 1.hour)
    create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_b", effective_from: effective_from + 1.hour)

    expect { result }.not_to change(WalletStamp, :count)
  end

  describe "rows with the same effective_from" do
    let(:valid_from) { effective_from - 1.hour }

    before do
      ActiveRecord::Base.connection.execute("SET LOCAL enable_indexscan = off")
      ActiveRecord::Base.connection.execute("SET LOCAL enable_bitmapscan = off")
    end

    it "compares with the greater id when created_at is equal" do
      created_at = effective_from - 2.hours
      create(:wallet_stamp, id: "00000000-0000-4000-8000-000000000001", customer:, organization:, wallet_code: "wallet_a", effective_from: valid_from, created_at:)
      create(:wallet_stamp, id: "00000000-0000-4000-8000-000000000002", customer:, organization:, wallet_code: "wallet_b", effective_from: valid_from, created_at:)

      expect { described_class.call(customer:, wallet_code: "wallet_b", effective_from:) }.not_to change(WalletStamp, :count)
    end

    it "compares with the later created_at, whatever the ids" do
      create(:wallet_stamp, id: "00000000-0000-4000-8000-000000000002", customer:, organization:, wallet_code: "wallet_b", effective_from: valid_from, created_at: effective_from - 3.hours)
      create(:wallet_stamp, id: "00000000-0000-4000-8000-000000000001", customer:, organization:, wallet_code: "wallet_a", effective_from: valid_from, created_at: effective_from - 2.hours)

      expect { described_class.call(customer:, wallet_code: "wallet_b", effective_from:) }.to change(WalletStamp, :count).by(1)
    end
  end

  it "takes the customer's wallet_stamp lock" do
    allow(Customers::LockService).to receive(:call!).and_call_original

    result

    expect(Customers::LockService).to have_received(:call!).with(customer:, scope: :wallet_stamp)
  end

  it "writes inside the caller's transaction" do
    ActiveRecord::Base.transaction(requires_new: true) do
      result
      expect(stamps.count).to eq(1)
      raise ActiveRecord::Rollback
    end

    expect(stamps).to be_empty
  end

  context "with force" do
    subject(:result) { described_class.call(customer:, wallet_code:, effective_from:, force: true) }

    it "repeats the code of a row that has already taken effect" do
      create(:wallet_stamp, customer:, organization:, wallet_code:, effective_from: 1.day.ago.change(usec: 0))

      expect { result }.to change(stamps, :count).from(1).to(2)
    end

    context "with the flip time of the flag-on" do
      subject(:result) { described_class.call(customer:, wallet_code:, effective_from:, force: true, flipped_at:) }

      let(:flipped_at) { Time.current.floor(6) }

      it "repeats a code carried by a row created before the flip, even if it is still pending" do
        create(:wallet_stamp, customer:, organization:, wallet_code:, effective_from: 1.minute.from_now.change(usec: 0), created_at: flipped_at - 1.minute)

        expect { described_class.call!(customer:, wallet_code:, effective_from: 2.minutes.from_now, force: true, flipped_at:) }
          .to change(WalletStamp, :count).by(1)
      end

      it "does not repeat a code carried by a row created at or after the flip" do
        create(:wallet_stamp, customer:, organization:, wallet_code:, effective_from: 1.day.ago.change(usec: 0), created_at: flipped_at)

        expect { described_class.call!(customer:, wallet_code:, effective_from: 2.minutes.from_now, force: true, flipped_at:) }
          .not_to change(WalletStamp, :count)
      end
    end

    it "does not repeat the code of a row that is still pending" do
      create(:wallet_stamp, customer:, organization:, wallet_code:, effective_from: 1.minute.from_now.change(usec: 0))

      expect { described_class.call!(customer:, wallet_code:, effective_from: 2.minutes.from_now, force: true) }.not_to change(WalletStamp, :count)
    end
  end
end
