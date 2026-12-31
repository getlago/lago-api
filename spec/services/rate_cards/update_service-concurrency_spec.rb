# frozen_string_literal: true

require "rails_helper"

RSpec.describe RateCards::UpdateService, transaction: false do
  subject(:result) { described_class.call(rate_card:, params: {currency: "USD"}) }

  let(:organization) { create(:organization) }
  let(:catalog_plan) { create(:catalog_plan, organization:, currency: "EUR") }
  let(:rate_card) { create(:rate_card, organization:, currency: "EUR") }
  let(:locked) { Queue.new }
  let(:release) { Queue.new }

  before { [catalog_plan, rate_card] }

  around { |example| Timeout.timeout(30) { example.run } }

  after { release << true }

  # Runs the block in another transaction, which commits once the service waits for the rate card.
  def call_during
    holder = in_thread do
      ActiveRecord::Base.transaction do
        yield
        locked << true
        release.pop
      end
    end
    locked.pop

    caller = in_thread { result }
    expect(caller.join(0.5)).to be_nil

    release << true
    [holder, caller].each(&:join)
  end

  def in_thread(&block)
    Thread.new { ActiveRecord::Base.connection_pool.with_connection(&block) }.tap { it.report_on_exception = false }
  end

  def attach_card
    PlanRateCards::CreateService.call!(
      catalog_plan: CatalogPlan.find(catalog_plan.id), params: {rate_card_code: rate_card.code, units: "10"}
    )
  end

  it "refuses another currency when the card is added to a plan" do
    call_during { attach_card }

    expect(result.error.messages).to eq(currency: ["attached_to_plan_or_subscription"])
    expect(rate_card.reload.currency).to eq("EUR")
  end

  it "refuses another currency when the card gets its first rate" do
    call_during do
      RateCardRates::CreateService.call!(
        rate_card: RateCard.find(rate_card.id),
        params: {code: "first", rate_model: "standard", rate_properties: {"amount" => "10"}, billing_interval_unit: "month"}
      )
    end

    expect(result.error.messages).to eq(currency: ["not_editable_with_rates"])
    expect(rate_card.reload.currency).to eq("EUR")
  end

  it "answers not found when the card is deleted" do
    call_during { RateCards::DestroyService.call!(rate_card: RateCard.find(rate_card.id)) }

    expect(result.error).to be_a(BaseService::NotFoundFailure)
    expect(result.error.resource).to eq("rate_card")
  end
end
