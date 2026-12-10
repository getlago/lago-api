# frozen_string_literal: true

require "rails_helper"

RSpec.describe WalletStamps::StopService do
  subject(:result) { described_class.call(customer:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:now) { Time.zone.parse("2026-12-05 10:00:00.789") }

  def stamps
    WalletStamp.where(customer_id: customer.id).order(:effective_from, :created_at)
  end

  def stamp_rows
    stamps.pluck(:wallet_code, :effective_from)
  end

  def create_stamp(code, effective_from)
    create(:wallet_stamp, customer:, organization:, wallet_code: code, effective_from: Time.zone.parse(effective_from))
  end

  around { |example| travel_to(now) { example.run } }

  context "when the row valid now carries a code" do
    before { create_stamp("wallet_a", "2026-12-05 09:00:00") }

    it "appends a nil row effective now, without the sub-second part" do
      expect { result }.to change(stamps, :count).from(1).to(2)

      stamp = stamps.last
      expect(stamp).to have_attributes(
        organization_id: organization.id,
        customer_id: customer.id,
        wallet_code: nil,
        effective_from: Time.zone.parse("2026-12-05 10:00:00")
      )
      expect(result).to be_success
    end

    it "appends nothing the second time" do
      described_class.call!(customer:)

      expect { described_class.call!(customer:) }.not_to change(WalletStamp, :count)
    end
  end

  context "when the row valid now is already nil" do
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

  context "when a row is pending after now" do
    before do
      create_stamp("wallet_a", "2026-12-05 09:00:00")
      create_stamp("wallet_b", "2026-12-05 10:01:00")
    end

    it "appends nil at now and at the pending time so the pending row cannot stamp later" do
      result

      expect(stamp_rows).to eq([
        ["wallet_a", Time.zone.parse("2026-12-05 09:00:00")],
        [nil, Time.zone.parse("2026-12-05 10:00:00")],
        ["wallet_b", Time.zone.parse("2026-12-05 10:01:00")],
        [nil, Time.zone.parse("2026-12-05 10:01:00")]
      ])
    end

    it "leaves the code valid at every instant nil from now on" do
      result

      latest = WalletStamp
        .where(customer_id: customer.id)
        .order(effective_from: :desc, created_at: :desc, id: :desc)
        .first
      expect(latest.wallet_code).to be_nil
    end
  end

  context "when a pending row is already nil" do
    before do
      create_stamp("wallet_a", "2026-12-05 09:00:00")
      create_stamp(nil, "2026-12-05 10:01:00")
    end

    it "appends nil at now only" do
      expect { result }.to change(stamps, :count).by(1)
      expect(stamps.pluck(:wallet_code, :effective_from)).to include([nil, Time.zone.parse("2026-12-05 10:00:00")])
    end
  end

  context "when the flag is on" do
    let(:organization) { create(:organization, feature_flags: ["top_prio_wallet_stamping"]) }

    before { create_stamp("wallet_a", "2026-12-05 09:00:00") }

    it "writes nothing" do
      expect { result }.not_to change(WalletStamp, :count)
    end
  end

  context "when the flag is turned on after the organization was loaded" do
    before { create_stamp("wallet_a", "2026-12-05 09:00:00") }

    it "writes nothing" do
      customer.organization
      Organization.where(id: organization.id).update_all(feature_flags: ["top_prio_wallet_stamping"]) # rubocop:disable Rails/SkipsModelValidations

      expect { result }.not_to change(WalletStamp, :count)
    end
  end

  context "when the flag is turned on while the lock is held" do
    before { create_stamp("wallet_a", "2026-12-05 09:00:00") }

    it "re-reads the flag inside the lock and writes nothing" do
      allow(Customers::LockService).to receive(:call!).and_wrap_original do |original, **args, &block|
        original.call(**args) do
          Organization.where(id: organization.id).update_all(feature_flags: ["top_prio_wallet_stamping"]) # rubocop:disable Rails/SkipsModelValidations
          block.call
        end
      end

      expect { result }.not_to change(WalletStamp, :count)
    end
  end

  it "does not touch another customer's rows" do
    other = create(:customer, organization:)
    create(:wallet_stamp, customer: other, organization:, wallet_code: "wallet_a", effective_from: Time.zone.parse("2026-12-05 09:00:00"))

    expect { result }.not_to change { WalletStamp.where(customer_id: other.id).count }
  end
end
