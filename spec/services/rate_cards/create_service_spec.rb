# frozen_string_literal: true

require "rails_helper"

RSpec.describe RateCards::CreateService do
  subject(:result) { described_class.call(product:, params:) }

  let_it_be(:organization, refind: true) { create(:organization, feature_flags: ["product_catalog"]) }
  # The shared params set proration: true, which requires a recurring metric.
  let_it_be(:metric) { create(:billable_metric, organization:, aggregation_type: "sum_agg", recurring: true, field_name: "amount") }
  let(:product) { create(:product, organization:, billable_metric: metric) }

  let(:params) do
    {
      name: "Growth USD",
      code: "growth_usd",
      description: "Growth tier pricing in USD",
      currency: "USD",
      billing_timing: "arrears",
      proration: true
    }
  end

  let(:activity_log_calls) { [] }

  before do
    allow(Utils::ActivityLog).to receive(:produce) do |*args, **kwargs, &block|
      activity_log_calls << {args:, kwargs:, block:}
    end
  end

  it "creates a rate card" do
    expect { result }.to change(RateCard, :count).by(1)

    rate_card = result.rate_card
    expect(rate_card.product).to eq(product)
    expect(rate_card.name).to eq("Growth USD")
    expect(rate_card.code).to eq("growth_usd")
    expect(rate_card.currency).to eq("USD")
    expect(rate_card.billing_timing).to eq("arrears")
    expect(rate_card.display_on_invoice).to be(true)
    expect(rate_card.regroup_paid_fees).to be_nil
  end

  context "when hiding fees on a fixed product" do
    let(:product) { create(:product, :fixed, organization:) }

    before do
      params[:billing_timing] = "advance"
      params[:display_on_invoice] = false
      params[:proration] = false
    end

    it "rejects it with a product-type error" do
      expect(result).not_to be_success
      expect(result.error.messages[:display_on_invoice]).to eq(["not_allowed_for_product_type"])
    end
  end

  context "when regroup_paid_fees is explicitly null" do
    before { params[:regroup_paid_fees] = nil }

    it "stores null (the fee stays standalone)" do
      expect(result).to be_success
      expect(result.rate_card.regroup_paid_fees).to be_nil
    end
  end

  context "when proration is omitted" do
    let(:params) { {name: "No proration", code: "no_proration", currency: "USD"} }

    it "falls back to the column default" do
      expect(result.rate_card.proration).to be(false)
    end
  end

  context "when proration is explicitly null" do
    before { params[:proration] = nil }

    it "falls back to the column default instead of inserting NULL" do
      expect(result).to be_success
      expect(result.rate_card.proration).to be(false)
    end
  end

  context "when proration is not a boolean" do
    before { params[:proration] = "hello" }

    it "returns a validation failure instead of coercing to true" do
      expect(result).not_to be_success
      expect(result.error.messages[:proration]).to eq(["value_is_invalid"])
    end
  end

  it "publishes rate_card.created to both channels" do
    expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with do |*args|
      expect(args).to eq(["rate_card.created", result.rate_card])
    end

    rate_card = result.rate_card
    expect(Utils::ActivityLog).to have_received(:produce).with(
      rate_card,
      "rate_card.created",
      after_commit: true
    )
    activity_call = activity_log_calls.find { |call| call[:args] == [rate_card, "rate_card.created"] }
    expect(activity_call.fetch(:block)).to be_a(Proc)
  end

  context "with nested rates" do
    # A prorated card requires a recurring metric for its rates to be valid.
    let_it_be(:product) do
      metric = create(:billable_metric, organization:, aggregation_type: "sum_agg", recurring: true, field_name: "amount")
      create(:product, organization:, billable_metric: metric)
    end

    before do
      params[:rates] = [
        {
          code: "launch_price",
          effective_from: 1.minute.ago.beginning_of_day.iso8601,
          rate_model: "standard",
          rate_properties: {"amount" => "10"},
          billing_interval_unit: "month"
        },
        {
          code: "standard_price",
          effective_from: 1.month.from_now.beginning_of_day.iso8601,
          rate_model: "standard",
          rate_properties: {"amount" => "12"},
          billing_interval_unit: "month"
        }
      ]
    end

    it "creates the card with its rates in one call" do
      expect { result }.to change(RateCardRate, :count).by(2)

      rates = result.rate_card.rates.order(:effective_from)
      expect(rates.first.status).to eq("active")
      expect(rates.last.status).to eq("pending")
    end

    it "does not produce per-rate activity logs" do
      result
      expect(Utils::ActivityLog).not_to have_received(:produce).with(anything, "rate_card.updated", any_args)
      expect(Utils::ActivityLog).not_to have_received(:produce).with(anything, "rate_card_rate.created", any_args)
    end

    it "only enqueues the parent rate_card.created event for nested rates" do
      expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with do |*args|
        expect(args).to eq(["rate_card.created", result.rate_card])
      end
      expect(Utils::ActivityLog).to have_received(:produce).with(
        result.rate_card,
        "rate_card.created",
        after_commit: true
      )
      expect(Utils::ActivityLog).not_to have_received(:produce).with(anything, "rate_card_rate.created", any_args)
    end

    context "when the first rate is in the past" do
      around { |example| travel_to(Time.utc(2026, 12, 7, 10)) { example.run } }

      before { params[:rates][0][:effective_from] = "2026-01-01T00:00:00Z" }

      it "creates it with that date" do
        expect(result).to be_success
        expect(result.rate_card.rates.order(:effective_from).map(&:effective_from))
          .to eq([Time.utc(2026, 1, 1), 1.month.from_now.beginning_of_day])
      end
    end

    context "when the first rate has no effective_from" do
      before { params[:rates][0].delete(:effective_from) }

      it "creates it at the minimum date" do
        expect(result).to be_success
        expect(result.rate_card.rates.find_by(code: "launch_price").effective_from).to eq(Time.utc(1970, 1, 1))
      end
    end

    context "when the second rate is in the past" do
      around { |example| travel_to(Time.utc(2026, 12, 7, 10)) { example.run } }

      before do
        params[:rates][0][:effective_from] = "2026-01-01T00:00:00Z"
        params[:rates][1][:effective_from] = "2026-06-01T00:00:00Z"
      end

      it "returns a validation failure under the path of that rate and creates nothing" do
        expect { result }.to not_change(RateCard, :count).and not_change(RateCardRate, :count)
        expect(result.error.messages).to eq("rates[1].effective_from": ["must_not_be_before_today"])
      end
    end

    context "when the second rate has no effective_from" do
      before { params[:rates][1].delete(:effective_from) }

      it "returns a validation failure under the path of that rate and creates nothing" do
        expect { result }.to not_change(RateCard, :count).and not_change(RateCardRate, :count)
        expect(result.error.messages).to eq("rates[1].effective_from": ["value_is_mandatory"])
      end
    end

    context "when a nested rate is invalid" do
      before { params[:rates] = [{code: "bad", rate_model: "standard", rate_properties: {}, billing_interval_unit: "month", effective_from: Time.current.beginning_of_day.iso8601}] }

      it "returns a validation failure under the path of the rate and creates nothing" do
        expect { result }.not_to change(RateCard, :count)
        expect(result).to be_a(described_class::Result)
        expect(result).not_to be_success
        expect(result.error.messages.keys).to eq([:"rates[0].rate_properties"])
      end

      it "does not enqueue a webhook" do
        expect { result }.not_to have_enqueued_job(SendWebhookJob)
      end
    end
  end

  context "when the catalog flag is disabled" do
    let(:organization) { create(:organization) }

    it "still schedules the webhook and activity for an unguarded direct service call" do
      expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with do |*args|
        expect(args).to eq(["rate_card.created", result.rate_card])
      end
      expect(result).to be_success
      expect(Utils::ActivityLog).to have_received(:produce).with(
        result.rate_card,
        "rate_card.created",
        after_commit: true
      )
    end
  end

  context "with taxes" do
    let(:tax1) { create(:tax, organization:) }
    let(:tax2) { create(:tax, organization:) }

    before { params[:tax_codes] = [tax1.code, tax2.code] }

    it "applies the taxes to the rate card" do
      expect(result).to be_success
      expect(result.rate_card.taxes).to match_array([tax1, tax2])
    end

    context "when a tax belongs to another organization" do
      let(:other_tax) { create(:tax) }

      before { params[:tax_codes] = [other_tax.code] }

      it "returns a tax not found failure and rolls back the rate card" do
        expect { result }.not_to change(RateCard, :count)

        expect(result).to be_a(described_class::Result)
        expect(result).not_to be_success
        expect(result.error.resource).to eq("tax")
      end
    end
  end

  context "with a product filter" do
    let(:filter) { create(:product_filter, organization:, product:) }

    before { params[:product_filter_id] = filter.id }

    it "scopes the card to the filter" do
      expect(result.rate_card.product_filter).to eq(filter)
    end

    context "when the filter belongs to another product" do
      let(:filter) { create(:product_filter, organization:) }

      it "returns a not found failure" do
        expect(result).not_to be_success
        expect(result.error.resource).to eq("product_filter")
      end
    end
  end

  context "when applied_pricing_unit_code is unknown" do
    before { params[:applied_pricing_unit_code] = "unknown" }

    it "returns a validation failure" do
      expect(result).not_to be_success
      expect(result.error.messages[:applied_pricing_unit_code]).to eq(["value_is_invalid"])
    end
  end

  context "when the code is already used on the product" do
    before { create(:rate_card, organization:, product:, code: "growth_usd") }

    it "returns a validation failure" do
      expect(result).not_to be_success
      expect(result.error.messages[:code]).to be_present
    end
  end

  context "when product is nil" do
    let(:product) { nil }

    it "returns a not found failure" do
      expect(result).not_to be_success
      expect(result.error.resource).to eq("product")
    end
  end

  context "when a concurrent request creates the same code" do
    before do
      create(:rate_card, organization:, code: "growth_usd")
      # The uniqueness validation ran before the concurrent request committed.
      allow_any_instance_of(ActiveRecord::Validations::UniquenessValidator).to receive(:validate_each) # rubocop:disable RSpec/AnyInstance
    end

    it "returns the validation error of a taken value" do
      expect(result.error.messages).to eq(code: ["value_already_exist"])
    end
  end
end
