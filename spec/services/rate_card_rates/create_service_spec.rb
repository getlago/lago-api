# frozen_string_literal: true

require "rails_helper"

RSpec.describe RateCardRates::CreateService do
  subject(:result) { described_class.call(rate_card:, params:) }

  # Lets, not let_it_be: a before_all would make the threads of the race below share one connection
  let(:organization) { create(:organization, feature_flags: ["product_catalog"]) }
  let(:rate_card) { create(:rate_card, organization:) }
  let(:params) do
    {
      code: "standard_price",
      effective_from: Time.current.beginning_of_day.iso8601,
      rate_model: "standard",
      rate_properties: {"amount" => "10"},
      billing_interval_count: 1,
      billing_interval_unit: "month"
    }
  end

  let(:activity_log_calls) { [] }

  before do
    create_default(:billable_metric)
    allow(Utils::ActivityLog).to receive(:produce) do |*args, **kwargs, &block|
      activity_log_calls << {args:, kwargs:, block:}
    end
  end

  it "creates an active rate when effective now" do
    expect { result }.to change(RateCardRate, :count).by(1)

    rate = result.rate_card_rate
    expect(rate.rate_model).to eq("standard")
    expect(rate.status).to eq("active")
    expect(rate.code).to eq("standard_price")
  end

  it "enqueues rate-change planning after commit" do
    expect { result }.to have_enqueued_job_after_commit(RateCardRates::ApplyRateChangeJob).with do |id|
      expect(id).to eq(result.rate_card_rate.id)
    end
  end

  context "with graduated tiers" do
    let(:params) do
      super().merge(
        rate_model: "graduated",
        rate_properties: {
          graduated_ranges: [
            {to_value: "10", flat_amount: "0", per_unit_amount: "1"},
            {to_value: nil, flat_amount: "0", per_unit_amount: "0.5"}
          ]
        }
      )
    end

    it "stores each tier starting where the previous one ends" do
      expect(result).to be_success
      expect(result.rate_card_rate.rate_properties["graduated_ranges"].map { it.values_at("from_value", "to_value") })
        .to eq([[0, 10], [10, nil]])
    end

    context "when a tier names its lower bound" do
      let(:params) do
        super().merge(rate_properties: {graduated_ranges: [{from_value: 0, to_value: nil, flat_amount: "0", per_unit_amount: "1"}]})
      end

      it "returns a validation failure" do
        expect { result }.not_to change(RateCardRate, :count)
        expect(result.error.messages[:graduated_ranges]).to eq(["from_value_not_allowed"])
      end
    end
  end

  context "when the code is missing" do
    before { params.delete(:code) }

    it "returns a validation failure" do
      expect(result).not_to be_success
      expect(result.error.messages[:code]).to be_present
    end

    it "does not enqueue a webhook" do
      expect { result }.not_to have_enqueued_job(SendWebhookJob)
    end

    it "does not enqueue rate-change planning" do
      expect { result }.not_to have_enqueued_job(RateCardRates::ApplyRateChangeJob)
    end
  end

  it "publishes rate_card_rate.created to both channels" do
    expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with do |*args|
      expect(args).to eq(["rate_card_rate.created", result.rate_card_rate])
    end

    rate = result.rate_card_rate
    expect(Utils::ActivityLog).to have_received(:produce).with(
      rate,
      "rate_card_rate.created",
      after_commit: true
    )
    activity_call = activity_log_calls.find { |call| call[:args] == [rate, "rate_card_rate.created"] }
    expect(activity_call.fetch(:block)).to be_a(Proc)
    expect(Utils::ActivityLog).not_to have_received(:produce).with(anything, "rate_card.updated", any_args)
  end

  context "when emit_events is false" do
    it "still schedules rate-change planning" do
      expect do
        described_class.call(rate_card:, params:, emit_events: false)
      end.to have_enqueued_job_after_commit(RateCardRates::ApplyRateChangeJob)
    end

    it "suppresses both activity and webhook events" do
      expect do
        described_class.call(rate_card:, params:, emit_events: false)
      end.not_to have_enqueued_job(SendWebhookJob)

      expect(Utils::ActivityLog).not_to have_received(:produce).with(anything, "rate_card_rate.created", any_args)
    end
  end

  context "when the catalog flag is disabled" do
    let(:organization) { create(:organization) }

    it "still schedules the webhook and activity for an unguarded direct service call" do
      expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with do |*args|
        expect(args).to eq(["rate_card_rate.created", result.rate_card_rate])
      end
      expect(result).to be_success
      expect(Utils::ActivityLog).to have_received(:produce).with(
        result.rate_card_rate,
        "rate_card_rate.created",
        after_commit: true
      )
    end
  end

  context "when effective_from is in the future" do
    before { params[:effective_from] = 1.month.from_now.beginning_of_day.iso8601 }

    it "creates a pending rate" do
      expect(result.rate_card_rate.status).to eq("pending")
    end
  end

  context "with an arrears card" do
    it "canonicalizes a datetime to its day's midnight" do
      params[:effective_from] = 1.month.from_now.change(hour: 17).iso8601

      expect(result).to be_success
      expect(result.rate_card_rate.effective_from).to eq(1.month.from_now.beginning_of_day)
    end

    it "accepts a bare date" do
      params[:effective_from] = 1.month.from_now.to_date.iso8601

      expect(result).to be_success
      expect(result.rate_card_rate.effective_from).to eq(1.month.from_now.beginning_of_day)
    end

    it "refuses a second rate on the same day whatever its time" do
      create(:rate_card_rate, organization:, rate_card:, effective_from: 1.month.from_now.beginning_of_day)
      params[:effective_from] = 1.month.from_now.change(hour: 17).iso8601

      expect(result).not_to be_success
      expect(result.error.messages[:effective_from]).to eq(["value_already_exist"])
    end
  end

  context "with an advance card" do
    let(:rate_card) { create(:rate_card, organization:, billing_timing: "advance") }

    it "keeps the full instant" do
      effective_at = 1.month.from_now.change(hour: 17)
      params[:effective_from] = effective_at.iso8601

      expect(result).to be_success
      expect(result.rate_card_rate.effective_from).to eq(effective_at)
    end

    it "converts a bare date to midnight" do
      params[:effective_from] = 1.month.from_now.to_date.iso8601

      expect(result).to be_success
      expect(result.rate_card_rate.effective_from).to eq(1.month.from_now.beginning_of_day)
    end

    # An advance card keeps instants, so two rates can share today. The past
    # bound lets both through and the timeline placement still decides.
    context "when an earlier instant of today is already active" do
      around { |example| travel_to(Time.zone.parse("2026-09-14 14:00")) { example.run } }

      before do
        create(:rate_card_rate, organization:, rate_card:, effective_from: Time.current.beginning_of_day + 1.hour)
        params[:effective_from] = (Time.current.beginning_of_day + 30.minutes).iso8601
      end

      it "returns a validation failure" do
        expect(result).not_to be_success
        expect(result.error.messages[:effective_from]).to eq(["must_be_after_active_rate"])
      end
    end
  end

  context "when an attached metered advance card receives its first rate" do
    let(:customer) { create(:customer, organization:) }
    let(:contract) { create(:contract, :pending, organization:, customer:) }
    let(:rate_card) { create(:rate_card, :advance, organization:) }
    let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:, rate_card:) }

    before do
      contract_rate_card
      create(:rate_phase, :contract_level, organization:, contract_rate_card:, position: 1)
    end

    it "adds the rate to the metered advance card" do
      expect(result).to be_success
      expect(result.rate_card_rate).to be_persisted
    end
  end

  context "when a rate is already active" do
    let!(:previous_rate) { create(:rate_card_rate, organization:, rate_card:, effective_from: 1.month.ago.beginning_of_day) }

    it "terminates the previous rate and activates the new one" do
      expect(result.rate_card_rate.status).to eq("active")
      expect(previous_rate.reload.status).to eq("terminated")
    end
  end

  # Organization#timezone resolves through the default billing entity.
  context "when the organization is west of the application zone" do
    # 01:00 UTC is still the 14th in Sao Paulo, so the 14th is that org's today.
    around { |example| travel_to(Time.utc(2026, 9, 15, 1, 0)) { example.run } }

    # An active rate takes the card out of the first-rate exception, so the today bound applies.
    before do
      organization.default_billing_entity.update!(timezone: "America/Sao_Paulo")
      create(:rate_card_rate, organization:, rate_card:, effective_from: 1.month.ago.beginning_of_day)
    end

    it "accepts the organization's today and saves its UTC midnight even on the next UTC day" do
      params[:effective_from] = "2026-09-14"

      expect(result).to be_success
      expect(result.rate_card_rate.reload.effective_from).to eq(Time.utc(2026, 9, 14))
    end

    it "still rejects the day before it" do
      params[:effective_from] = "2026-09-13"

      expect(result).not_to be_success
      expect(result.error.messages[:effective_from]).to eq(["must_not_be_before_today"])
    end
  end

  context "when the organization is east of the application zone" do
    # 15:00 UTC is already the 15th in Tokyo, so the server's own date is that
    # org's yesterday — the timezone tightens the bound here, it does not relax it.
    around { |example| travel_to(Time.utc(2026, 9, 14, 15, 0)) { example.run } }

    before do
      organization.default_billing_entity.update!(timezone: "Asia/Tokyo")
      create(:rate_card_rate, organization:, rate_card:, effective_from: 1.month.ago.beginning_of_day)
    end

    it "rejects the date the application zone is still on" do
      params[:effective_from] = "2026-09-14"

      expect(result).not_to be_success
      expect(result.error.messages[:effective_from]).to eq(["must_not_be_before_today"])
    end

    it "accepts that organization's today" do
      params[:effective_from] = "2026-09-15"

      expect(result).to be_success
    end
  end

  context "when the effective_from is yesterday on a card with an active rate" do
    before do
      create(:rate_card_rate, organization:, rate_card:, effective_from: 1.month.ago.beginning_of_day)
      params[:effective_from] = 1.day.ago.beginning_of_day.iso8601
    end

    it "returns a validation failure and creates nothing" do
      expect { result }.not_to change(RateCardRate, :count)
      expect(result).not_to be_success
      expect(result.error.messages[:effective_from]).to eq(["must_not_be_before_today"])
    end
  end

  context "when the effective_from is before an already active rate" do
    before do
      create(:rate_card_rate, organization:, rate_card:, effective_from: 1.day.ago.beginning_of_day)
      params[:effective_from] = 2.days.ago.beginning_of_day.iso8601
    end

    # The past bound is the broader rule and is reached first, so
    # must_be_after_active_rate no longer surfaces for a backdated value.
    it "returns a validation failure" do
      expect(result).not_to be_success
      expect(result.error.messages[:effective_from]).to eq(["must_not_be_before_today"])
    end
  end

  context "when the effective_from falls between the active rate and a pending rate" do
    before do
      create(:rate_card_rate, organization:, rate_card:, effective_from: 1.day.ago.beginning_of_day)
      create(:rate_card_rate, organization:, rate_card:, effective_from: 30.days.from_now.beginning_of_day)
      params[:effective_from] = 10.days.from_now.beginning_of_day.iso8601
    end

    it "creates the rate in the pending sequence" do
      expect(result).to be_success
      expect(result.rate_card_rate.status).to eq("pending")
    end
  end

  context "when rate_properties do not match the rate model" do
    before { params[:rate_properties] = {} }

    it "returns a validation failure" do
      expect(result).not_to be_success
      expect(result.error.messages[:rate_properties]).to be_present
    end
  end

  context "when the card has a pricing unit and no conversion rate is given" do
    let(:rate_card) { create(:rate_card, organization:, applied_pricing_unit_code: "credits") }

    it "returns a validation failure" do
      expect(result).not_to be_success
      expect(result.error.messages[:applied_pricing_unit_conversion_rate]).to be_present
    end
  end

  context "when rate_card is nil" do
    let(:rate_card) { nil }

    it "returns a not found failure" do
      expect(result).not_to be_success
      expect(result.error.resource).to eq("rate_card")
    end
  end

  context "when the card is attached to a subscription" do
    before { create(:contract_rate_card, organization:, rate_card:) }

    it "appends the rate" do
      expect(result).to be_success
      expect(result.rate_card_rate).to be_persisted
    end

    context "when the rate is backdated" do
      before { create(:rate_card_rate, organization:, rate_card:, effective_from: 1.month.ago.beginning_of_day) }

      it "still enforces the timeline placement" do
        params[:effective_from] = 2.months.ago.beginning_of_day.iso8601

        expect(result).not_to be_success
        expect(result.error.messages[:effective_from]).to eq(["must_not_be_before_today"])
      end
    end
  end

  context "when the card is on a plan that has contracts" do
    before do
      catalog_plan = create(:catalog_plan, organization:)
      create(:plan_rate_card, organization:, catalog_plan:, rate_card:)
      create(:contract, catalog_plan:, organization:)
    end

    it "appends the rate" do
      expect(result).to be_success
      expect(result.rate_card_rate).to be_persisted
    end
  end

  context "when the card has no rate and bills no one" do
    around { |example| travel_to(Time.utc(2026, 12, 7, 10)) { example.run } }

    context "when effective_from is earlier this year" do
      before { params[:effective_from] = "2026-01-01T00:00:00Z" }

      it "creates the rate with that date" do
        expect { result }.to change(RateCardRate, :count).by(1)
        expect(result.rate_card_rate.effective_from).to eq(Time.utc(2026, 1, 1))
        expect(result.rate_card_rate.status).to eq("active")
      end

      it "enqueues rate-change planning after commit" do
        expect { result }.to have_enqueued_job_after_commit(RateCardRates::ApplyRateChangeJob).with do |id|
          expect(id).to eq(result.rate_card_rate.id)
        end
      end
    end

    context "when effective_from is yesterday" do
      before { params[:effective_from] = "2026-12-06T00:00:00Z" }

      it "creates the rate with that date" do
        expect(result).to be_success
        expect(result.rate_card_rate.effective_from).to eq(Time.utc(2026, 12, 6))
      end
    end

    context "when an arrears card receives a past instant" do
      before { params[:effective_from] = "2026-01-01T13:45:00Z" }

      it "stores the midnight of that day" do
        expect(result).to be_success
        expect(result.rate_card_rate.effective_from).to eq(Time.utc(2026, 1, 1))
      end
    end

    context "when an advance card receives a past instant" do
      let(:rate_card) { create(:rate_card, :advance, organization:) }

      before { params[:effective_from] = "2026-01-01T13:45:00Z" }

      it "keeps the instant" do
        expect(result).to be_success
        expect(result.rate_card_rate.effective_from).to eq(Time.utc(2026, 1, 1, 13, 45))
      end
    end

    context "when effective_from is absent" do
      before { params.delete(:effective_from) }

      it "stores the minimum date" do
        expect(result).to be_success
        expect(result.rate_card_rate.effective_from).to eq(Time.utc(1970, 1, 1))
      end
    end

    context "when effective_from is nil" do
      before { params[:effective_from] = nil }

      it "stores the minimum date" do
        expect(result).to be_success
        expect(result.rate_card_rate.effective_from).to eq(Time.utc(1970, 1, 1))
      end
    end

    context "when effective_from is blank" do
      before { params[:effective_from] = "" }

      it "stores the minimum date" do
        expect(result).to be_success
        expect(result.rate_card_rate.effective_from).to eq(Time.utc(1970, 1, 1))
      end
    end

    context "when effective_from is the minimum date" do
      before { params[:effective_from] = "1970-01-01" }

      it "keeps it" do
        expect(result).to be_success
        expect(result.rate_card_rate.effective_from).to eq(Time.utc(1970, 1, 1))
      end
    end

    context "when effective_from is before the minimum date" do
      before { params[:effective_from] = "1969-12-31T23:59:59Z" }

      it "returns a validation failure and creates nothing" do
        expect { result }.not_to change(RateCardRate, :count)
        expect(result).not_to be_success
        expect(result.error.messages).to eq(effective_from: ["must_not_be_before_minimum_date"])
      end

      it "does not enqueue rate-change planning" do
        expect { result }.not_to have_enqueued_job(RateCardRates::ApplyRateChangeJob)
      end
    end

    context "when effective_from cannot be parsed" do
      before { params[:effective_from] = "not-a-date" }

      it "returns a validation failure" do
        expect { result }.not_to change(RateCardRate, :count)
        expect(result.error.messages[:effective_from]).to eq(["value_is_invalid"])
      end
    end

    context "when a past first rate has rate_properties that do not match the rate model" do
      before do
        params[:effective_from] = "2026-01-01T00:00:00Z"
        params[:rate_properties] = {}
      end

      it "returns the validation failure and creates nothing" do
        expect { result }.not_to change(RateCardRate, :count)
        expect(result).not_to be_success
        expect(result.error.messages[:rate_properties]).to be_present
      end
    end

    context "when its only rate was discarded" do
      before do
        create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 6, 1), deleted_at: Time.current)
        params[:effective_from] = "2026-01-01T00:00:00Z"
      end

      it "takes the first-rate exception" do
        expect(result).to be_success
        expect(result.rate_card_rate.effective_from).to eq(Time.utc(2026, 1, 1))
      end
    end

    context "when its only contract is canceled" do
      before do
        create(:contract_rate_card, organization:, rate_card:, contract: create(:contract, :canceled, organization:))
        params[:effective_from] = "2026-01-01T00:00:00Z"
      end

      it "takes the first-rate exception" do
        expect(result).to be_success
        expect(result.rate_card_rate.effective_from).to eq(Time.utc(2026, 1, 1))
      end
    end

    context "when its contract rate card is discarded" do
      before do
        create(:contract_rate_card, organization:, rate_card:, deleted_at: Time.current)
        params[:effective_from] = "2026-01-01T00:00:00Z"
      end

      it "takes the first-rate exception" do
        expect(result).to be_success
        expect(result.rate_card_rate.effective_from).to eq(Time.utc(2026, 1, 1))
      end
    end

    context "when its plan has only canceled contracts" do
      before do
        catalog_plan = create(:catalog_plan, organization:)
        create(:plan_rate_card, organization:, catalog_plan:, rate_card:)
        create(:contract, :canceled, catalog_plan:, organization:)
        params[:effective_from] = "2026-01-01T00:00:00Z"
      end

      it "takes the first-rate exception" do
        expect(result).to be_success
        expect(result.rate_card_rate.effective_from).to eq(Time.utc(2026, 1, 1))
      end
    end
  end

  context "when two creates race on an empty card", transaction: false do
    it "lets only one of them take the past first rate" do
      rate_card_id = rate_card.id
      arrived = Queue.new
      release = Queue.new
      # Holds each create once it has checked the card is empty, while it holds the rate card lock
      allow_any_instance_of(RateCard).to receive(:attached_to_subscriptions?).and_wrap_original do |original| # rubocop:disable RSpec/AnyInstance
        arrived << true
        release.pop
        original.call
      end

      create = lambda do |code, effective_from|
        Thread.new do
          ApplicationRecord.connection_pool.with_connection do
            described_class.call(rate_card: RateCard.find(rate_card_id), params: params.merge(code:, effective_from:))
          end
        end
      end
      first = create.call("first_price", 2.months.ago.beginning_of_day.iso8601)
      begin
        Timeout.timeout(10) { arrived.pop }
        second = create.call("second_price", 1.month.ago.beginning_of_day.iso8601)
        # The second create waits for the rate card lock, or reaches the emptiness check without it
        Timeout.timeout(10) { sleep(0.01) until lock_waits.positive? || arrived.size.positive? }
      ensure
        2.times { release << true }
      end

      results = [first, second].map { |thread| Timeout.timeout(10) { thread.value } }
      expect(results.map(&:success?)).to eq([true, false])
      expect(results.last.error.messages).to eq(effective_from: ["must_not_be_before_today"])
      expect(RateCard.find(rate_card_id).rates.pluck(:code)).to eq(["first_price"])
    end
  end

  context "when the card already has an active rate" do
    around { |example| travel_to(Time.utc(2026, 12, 7, 10)) { example.run } }

    let(:active_rate) { create(:rate_card_rate, organization:, rate_card:, code: "launch_price", effective_from: Time.utc(2026, 1, 1)) }

    before { active_rate }

    ["2026-12-01T00:00:00Z", "2025-12-01T00:00:00Z"].each do |effective_from|
      context "when effective_from is #{effective_from}" do
        before { params[:effective_from] = effective_from }

        it "returns a validation failure and leaves the rates unchanged" do
          expect { result }.not_to change(RateCardRate, :count)
          expect(result.error.messages).to eq(effective_from: ["must_not_be_before_today"])
          expect(rate_card.rates.reload).to eq([active_rate])
        end
      end
    end

    context "when effective_from is absent" do
      before { params.delete(:effective_from) }

      it "returns a validation failure" do
        expect { result }.not_to change(RateCardRate, :count)
        expect(result.error.messages[:effective_from]).to eq(["value_is_mandatory"])
      end
    end

    context "when effective_from is before the minimum date" do
      before { params[:effective_from] = "1969-12-31T23:59:59Z" }

      it "returns a validation failure" do
        expect { result }.not_to change(RateCardRate, :count)
        expect(result.error.messages).to eq(effective_from: ["must_not_be_before_minimum_date"])
      end
    end

    context "when effective_from is today" do
      before { params[:effective_from] = "2026-12-07" }

      it "creates the rate" do
        expect(result).to be_success
        expect(result.rate_card_rate.effective_from).to eq(Time.utc(2026, 12, 7))
      end
    end
  end

  context "when the card has only pending rates" do
    around { |example| travel_to(Time.utc(2026, 12, 7, 10)) { example.run } }

    before do
      create(:rate_card_rate, organization:, rate_card:, code: "later_price", effective_from: Time.utc(2027, 1, 1))
      params[:effective_from] = "2026-12-01T00:00:00Z"
    end

    it "returns a validation failure" do
      expect { result }.not_to change(RateCardRate, :count)
      expect(result.error.messages).to eq(effective_from: ["must_not_be_before_today"])
    end
  end

  context "when an empty card bills a contract" do
    around { |example| travel_to(Time.utc(2026, 12, 7, 10)) { example.run } }

    before { create(:contract_rate_card, organization:, rate_card:) }

    context "when effective_from is in the past" do
      before { params[:effective_from] = "2026-01-01T00:00:00Z" }

      it "returns a validation failure and creates nothing" do
        expect { result }.not_to change(RateCardRate, :count)
        expect(result.error.messages).to eq(effective_from: ["must_not_be_before_today"])
      end

      it "does not enqueue rate-change planning" do
        expect { result }.not_to have_enqueued_job(RateCardRates::ApplyRateChangeJob)
      end
    end

    context "when effective_from is absent" do
      before { params.delete(:effective_from) }

      it "returns a validation failure and creates nothing" do
        expect { result }.not_to change(RateCardRate, :count)
        expect(result.error.messages[:effective_from]).to eq(["value_is_mandatory"])
      end

      it "does not enqueue rate-change planning" do
        expect { result }.not_to have_enqueued_job(RateCardRates::ApplyRateChangeJob)
      end
    end
  end

  context "when an empty card is on a plan that has contracts" do
    around { |example| travel_to(Time.utc(2026, 12, 7, 10)) { example.run } }

    before do
      catalog_plan = create(:catalog_plan, organization:)
      create(:plan_rate_card, organization:, catalog_plan:, rate_card:)
      create(:contract, catalog_plan:, organization:)
    end

    context "when effective_from is in the past" do
      before { params[:effective_from] = "2026-01-01T00:00:00Z" }

      it "returns a validation failure and creates nothing" do
        expect { result }.not_to change(RateCardRate, :count)
        expect(result.error.messages).to eq(effective_from: ["must_not_be_before_today"])
      end

      it "does not enqueue rate-change planning" do
        expect { result }.not_to have_enqueued_job(RateCardRates::ApplyRateChangeJob)
      end
    end

    context "when effective_from is absent" do
      before { params.delete(:effective_from) }

      it "returns a validation failure and creates nothing" do
        expect { result }.not_to change(RateCardRate, :count)
        expect(result.error.messages[:effective_from]).to eq(["value_is_mandatory"])
      end
    end
  end

  context "when a graduated percentage rate has no ranges" do
    let(:params) do
      {
        code: "gp",
        effective_from: Time.current,
        rate_model: "graduated_percentage",
        rate_properties: {},
        billing_interval_unit: "month"
      }
    end

    it "returns a validation failure instead of raising" do
      expect(result).not_to be_success
      expect(result.error.messages[:rate_properties]).to be_present
    end
  end

  context "when a concurrent request creates the same code" do
    before do
      create(:rate_card_rate, organization:, rate_card:, code: "standard_price", effective_from: 1.month.from_now)
      # The uniqueness validation ran before the concurrent request committed.
      allow_any_instance_of(ActiveRecord::Validations::UniquenessValidator).to receive(:validate_each) # rubocop:disable RSpec/AnyInstance
    end

    it "returns the validation error of a taken value" do
      expect(result.error.messages).to eq(code: ["value_already_exist"])
    end
  end

  context "when a concurrent request creates a rate on the same date" do
    before do
      create(:rate_card_rate, organization:, rate_card:, code: "other_price", effective_from: params[:effective_from])
      # The uniqueness validation ran before the concurrent request committed.
      allow_any_instance_of(RateCardRate).to receive(:validate_effective_from_is_appended) # rubocop:disable RSpec/AnyInstance
    end

    it "returns the validation error of a taken value" do
      expect(result.error.messages).to eq(effective_from: ["value_already_exist"])
    end
  end
end
