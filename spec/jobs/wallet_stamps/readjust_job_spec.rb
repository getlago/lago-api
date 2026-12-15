# frozen_string_literal: true

require "rails_helper"

RSpec.describe WalletStamps::ReadjustJob, cache: :memory do
  let(:organization) { create(:organization, clickhouse_events_store: true, feature_flags: ["top_prio_wallet_stamping"]) }
  let(:customer) { create(:customer, organization:) }
  let(:key) { ["sub", "2026-12-01T00:00:00Z", "bm", "wallet_a"] }
  let(:overflow) { {key => {"wallet_b" => 500}} }
  let(:watermark) { Time.zone.parse("2026-12-14 10:00:00") }
  let(:amounts) { {"split" => true} }
  let(:refresh_result) do
    Customers::RefreshWalletsService::Result.new.tap do
      it.overflow = overflow
      it.watermark = watermark
      it.billable_metric_amounts = amounts
    end
  end
  let(:skipped) { [] }
  let(:plan_result) do
    WalletStamps::Readjustments::PlanService::Result.new.tap do
      it.moves = []
      it.skipped = skipped
    end
  end
  let(:stored_overflow) { overflow }
  let(:marker) { WalletStamps::Readjustments::Marker.read(customer) }

  def enqueued_readjustments
    ActiveJob::Base.queue_adapter.enqueued_jobs.select { it["job_class"] == "WalletStamps::ReadjustJob" }
  end

  before do
    allow(Customers::RefreshWalletsService).to receive(:call!).and_return(refresh_result)
    allow(WalletStamps::Readjustments::PlanService).to receive(:call!).and_return(plan_result)
    allow(WalletStamps::Readjustments::DetectService).to receive(:for_customer).and_return(
      WalletStamps::Readjustments::DetectService::Result.new.tap { it.overflow = stored_overflow }
    )
  end

  it "runs on the queue of the wallet refresh" do
    expect(described_class.new(customer).queue_name).to eq(Customers::RefreshWalletJob.new(customer).queue_name)
  end

  it_behaves_like "a unique job" do
    let(:job_args) { [customer] }
  end

  context "with the lock manager on" do
    around do |example|
      ActiveJob::Uniqueness.reset_manager!
      example.run
      ActiveJob::Uniqueness.test_mode!
    end

    it "lets an arming refresh queue a run while one executes, so the overflow it saw is not dropped" do
      described_class.perform_later(customer)
      allow(Customers::RefreshWalletsService).to receive(:call!) do
        described_class.perform_later(customer)
        refresh_result
      end

      expect { described_class.perform_now(customer) }.to change { enqueued_readjustments.size }.by(1) # rubocop:disable RSpec/ExpectChange
    end

    it "drops a second perform while the first holds the runtime lock, so two runs never overlap" do
      calls = 0
      allow(Customers::RefreshWalletsService).to receive(:call!) do
        calls += 1
        described_class.perform_now(customer) if calls == 1
        refresh_result
      end

      described_class.perform_now(customer)

      expect(Customers::RefreshWalletsService).to have_received(:call!).once
    end

    it "keeps the lock of the run queued while it ran when it gives up on throttling" do
      error = BaseService::TooManyProviderRequestsFailure.new(BaseService::Result.new, provider_name: :anrok, error: StandardError.new("too many requests"))
      allow(Customers::RefreshWalletsService).to receive(:call!) do
        described_class.perform_later(customer)
        raise error
      end
      allow(Rails.logger).to receive(:warn)
      job = described_class.new(customer)
      job.exception_executions = {"[BaseService::TooManyProviderRequestsFailure]" => 9}

      expect { job.perform_now }.not_to raise_error
      expect(Rails.logger).to have_received(:warn).with(a_string_including("reached max throttling retry attempts"))
      expect { described_class.perform_later(customer) }.not_to change { enqueued_readjustments.size } # rubocop:disable RSpec/ExpectChange
      expect(enqueued_readjustments.size).to eq(1)
    end

    it "frees the runtime lock when the run ends" do
      2.times { described_class.perform_now(customer) }

      expect(Customers::RefreshWalletsService).to have_received(:call!).twice
    end
  end

  it "refreshes without arming, then plans with the watermark and the split of that refresh" do
    expect(described_class.perform_now(customer)).to eq(plan_result)

    expect(Customers::RefreshWalletsService).to have_received(:call!).with(customer:, arm: false)
    expect(WalletStamps::Readjustments::PlanService).to have_received(:call!).with(customer:, watermark:, amounts:)
  end

  it "writes the marker with the overflow it planned against, after the plan" do
    allow(WalletStamps::Readjustments::PlanService).to receive(:call!) do
      expect(WalletStamps::Readjustments::Marker.read(customer)).to eq({})
      plan_result
    end

    described_class.perform_now(customer)

    expect(marker).to eq({overflow:})
  end

  it "plans with the later watermark of a later run" do
    described_class.perform_now(customer)
    later = watermark + 5.minutes
    allow(Customers::RefreshWalletsService).to receive(:call!).and_return(refresh_result.tap { it.watermark = later })

    described_class.perform_now(customer)

    expect(WalletStamps::Readjustments::PlanService).to have_received(:call!).with(hash_including(watermark: later))
  end

  it "writes no marker when the plan fails" do
    allow(WalletStamps::Readjustments::PlanService).to receive(:call!).and_raise(StandardError, "boom")

    expect { described_class.perform_now(customer) }.to raise_error(StandardError, "boom")

    expect(marker).to eq({})
  end

  context "when the plan skipped one of the keys it was given" do
    let(:skipped_key) { ["sub", "2026-10-01T00:00:00Z", "bm2", "wallet_a"] }
    let(:overflow) { {key => {"wallet_b" => 500}, skipped_key => {"wallet_b" => 700}} }
    let(:stored_overflow) { overflow }
    let(:skipped) { [{reason: :draft_with_coupons, subscription_id: "sub", period_start: "2026-10-01T00:00:00Z", billable_metric_id: "bm2", charge_id: "ch", invoice_id: "inv"}] }

    it "writes the planned keys into the marker and the skipped ones into the skip entry, so a reason that goes away is asked about again" do
      described_class.perform_now(customer)

      expect(marker).to eq({overflow: {key => {"wallet_b" => 500}}})
      expect(WalletStamps::Readjustments::Marker.read_skip(customer)).to eq({overflow: {skipped_key => {"wallet_b" => 700}}})
    end

    it "leaves no entry to compare against that the next refresh would find moved by 100 subunits" do
      described_class.perform_now(customer)
      known = marker[:overflow].merge(WalletStamps::Readjustments::Marker.read_skip(customer)[:overflow])

      expect(WalletStamps::Readjustments::Marker.meaningful_change?(previous: known, current: overflow)).to be(false)
    end

    context "when the plan no longer skips the key" do
      let(:skipped) { [] }

      it "clears a skip entry that held it" do
        WalletStamps::Readjustments::Marker.write_skip(customer, overflow: {skipped_key => {"wallet_b" => 700}})
        allow(WalletStamps::Readjustments::PlanService).to receive(:call!).and_return(plan_result)

        described_class.perform_now(customer)

        expect(marker).to eq({overflow:})
        expect(WalletStamps::Readjustments::Marker.read_skip(customer)).to eq({})
      end
    end
  end

  context "when the plan found the billed set of a period not adding up to its invoice" do
    let(:mismatch) { {reason: :billed_units_mismatch, subscription_id: "sub", period_start: "2026-12-01T00:00:00Z", billable_metric_id: "bm", charge_id: "ch", invoice_id: "inv-1"} }
    let(:skipped) { [mismatch] }

    it "remembers the invoice it found so, apart from the skip entry that expires, so the refresh does not arm for it again" do
      described_class.perform_now(customer)

      expect(WalletStamps::Readjustments::Marker.unproven(customer)).to eq({["sub", "2026-12-01T00:00:00Z", "bm"] => "inv-1"})
    end

    it "keeps what it remembered of the periods it did not plan" do
      WalletStamps::Readjustments::Marker.write_unproven(customer, {["sub", "2026-10-01T00:00:00Z", "bm2"] => "inv-0"})

      described_class.perform_now(customer)

      expect(WalletStamps::Readjustments::Marker.unproven(customer)).to eq({["sub", "2026-10-01T00:00:00Z", "bm2"] => "inv-0", ["sub", "2026-12-01T00:00:00Z", "bm"] => "inv-1"})
    end

    context "when a later plan proves the period" do
      it "forgets it" do
        described_class.perform_now(customer)
        allow(WalletStamps::Readjustments::PlanService).to receive(:call!).and_return(plan_result.tap { it.skipped = [] })

        described_class.perform_now(customer)

        expect(WalletStamps::Readjustments::Marker.unproven(customer)).to eq({})
      end
    end

    context "when the plan skips the period for another reason" do
      let(:skipped) { [mismatch.merge(reason: :draft_with_coupons)] }

      it "remembers no mismatch" do
        described_class.perform_now(customer)

        expect(WalletStamps::Readjustments::Marker.unproven(customer)).to eq({})
      end
    end
  end

  describe "#remember" do
    let(:other_code_key) { ["sub", "2026-12-01T00:00:00Z", "bm", "wallet_b"] }
    let(:overflow) { {key => {"wallet_b" => 500}, other_code_key => {"wallet_b" => 700}} }

    it "puts the left out keys, at the grain of the overflow, into the skip entry and the others into the marker" do
      described_class.new(customer).send(:remember, customer, overflow, [other_code_key])

      expect(marker).to eq({overflow: {key => {"wallet_b" => 500}}})
      expect(WalletStamps::Readjustments::Marker.read_skip(customer)).to eq({overflow: {other_code_key => {"wallet_b" => 700}}})
    end
  end

  context "when the refresh found no overflow" do
    let(:overflow) { {} }

    it "clears the marker" do
      WalletStamps::Readjustments::Marker.write(customer, overflow: {key => {"wallet_b" => 500}})

      described_class.perform_now(customer)

      expect(marker).to eq({})
    end
  end

  context "when the stored overflow is the one it planned against" do
    it "enqueues no further run" do
      described_class.perform_now(customer)

      expect(enqueued_readjustments).to be_empty
    end
  end

  context "when the overflow moved while it ran" do
    let(:stored_overflow) { {key => {"wallet_b" => 900}} }

    it "enqueues another run, delayed like the arming refresh" do
      described_class.perform_now(customer)

      expect(enqueued_readjustments.size).to eq(1)
      expect(Time.zone.parse(enqueued_readjustments.first["scheduled_at"])).to be_within(2.seconds).of(Time.current + 150.seconds)
    end
  end

  context "when another wallet took the bucket while it ran, the total staying the same" do
    let(:stored_overflow) { {key => {"wallet_c" => 500}} }

    it "enqueues another run" do
      described_class.perform_now(customer)

      expect(enqueued_readjustments.size).to eq(1)
    end
  end

  context "when a cent of rounding moved the overflow while it ran" do
    let(:stored_overflow) { {key => {"wallet_b" => 501}} }

    it "enqueues nothing" do
      described_class.perform_now(customer)

      expect(enqueued_readjustments).to be_empty
    end
  end

  context "when the customer has a tax error" do
    before { create(:error_detail, owner: customer, organization:, error_code: "tax_error") }

    it "does nothing" do
      described_class.perform_now(customer)

      expect(Customers::RefreshWalletsService).not_to have_received(:call!)
      expect(WalletStamps::Readjustments::PlanService).not_to have_received(:call!)
    end
  end

  context "when the refresh fails on an invalid customer address" do
    before do
      allow(Customers::RefreshWalletsService).to receive(:call!).and_raise(
        BaseService::ValidationFailure.new(
          BaseService::Result.new,
          messages: {tax_error: [Integrations::Aggregator::Taxes::BaseService::CUSTOMER_ADDRESS_INVALID]}
        )
      )
    end

    it "records the tax error on the customer and plans nothing" do
      described_class.perform_now(customer)

      expect(customer.error_details.tax_error).to exist
      expect(WalletStamps::Readjustments::PlanService).not_to have_received(:call!)
    end
  end

  context "when the refresh fails otherwise" do
    before do
      allow(Customers::RefreshWalletsService).to receive(:call!).and_raise(
        BaseService::ValidationFailure.new(BaseService::Result.new, messages: {base: ["nope"]})
      )
    end

    it "raises" do
      expect { described_class.perform_now(customer) }.to raise_error(BaseService::ValidationFailure)
    end
  end

  context "when the wallets were changed under it" do
    before do
      calls = 0
      allow(Customers::RefreshWalletsService).to receive(:call!) do
        calls += 1
        raise ActiveRecord::StaleObjectError.new(Wallet.new, "update") if calls == 1

        refresh_result
      end
    end

    it "retries" do
      perform_enqueued_jobs { described_class.perform_later(customer) }

      expect(WalletStamps::Readjustments::PlanService).to have_received(:call!).once
    end
  end

  context "when the flag is turned off between the check and the refresh" do
    let(:refresh_result) { Customers::RefreshWalletsService::Result.new }

    it "plans nothing and writes no marker" do
      described_class.perform_now(customer)

      expect(WalletStamps::Readjustments::PlanService).not_to have_received(:call!)
      expect(marker).to eq({})
      expect(WalletStamps::Readjustments::Marker.read_skip(customer)).to eq({})
    end
  end

  describe "#lock_key_arguments" do
    it "keys the uniqueness on the customer only, whatever arguments a writer adds" do
      job = described_class.new(customer, "another argument")

      expect(job.lock_key_arguments).to eq([customer])
    end
  end

  context "when the flag is off" do
    let(:organization) { create(:organization) }

    it "does nothing" do
      described_class.perform_now(customer)

      expect(Customers::RefreshWalletsService).not_to have_received(:call!)
      expect(WalletStamps::Readjustments::PlanService).not_to have_received(:call!)
    end
  end
end
