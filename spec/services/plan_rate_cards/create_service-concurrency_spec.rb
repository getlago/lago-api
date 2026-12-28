# frozen_string_literal: true

require "rails_helper"

RSpec.describe PlanRateCards::CreateService, transaction: false do
  subject(:result) { described_class.call(catalog_plan:, params: {rate_card_code: rate_card.code, units: "10"}) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:catalog_plan) { create(:catalog_plan, organization:) }
  let(:rate_card) { create(:rate_card, organization:) }
  let(:locked) { Queue.new }
  let(:release) { Queue.new }

  before { [customer, catalog_plan, rate_card] }

  around { |example| Timeout.timeout(30) { example.run } }

  after { release << true }

  # Runs the block in another transaction, which commits once the service waits for what it locks.
  def create_card_during
    holder = in_thread do
      ActiveRecord::Base.transaction do
        yield CatalogPlan.find(catalog_plan.id)
        locked << true
        release.pop
      end
    end
    locked.pop

    creator = in_thread { result }
    expect(creator.join(0.5)).to be_nil

    release << true
    [holder, creator].each(&:join)
  end

  def in_thread(&block)
    Thread.new { ActiveRecord::Base.connection_pool.with_connection(&block) }.tap { it.report_on_exception = false }
  end

  it "refuses the rate card when a contract starts following the plan" do
    create_card_during { |plan| create(:contract, organization:, customer:, catalog_plan: plan) }

    expect(result.error.messages).to eq(plan: ["plan_locked"])
    expect(PlanRateCard.count).to eq(0)
  end

  it "compares the rate card's currency with the plan's new one" do
    create_card_during { |plan| CatalogPlans::UpdateService.call!(catalog_plan: plan, params: {currency: "USD"}) }

    expect(result.error.messages).to eq(currency: ["currency_does_not_match"])
    expect(PlanRateCard.count).to eq(0)
  end

  it "answers not found when the plan is deleted" do
    create_card_during { |plan| CatalogPlans::DestroyService.call!(catalog_plan: plan) }

    expect(result.error).to be_a(BaseService::NotFoundFailure)
    expect(result.error.resource).to eq("plan")
    expect(PlanRateCard.count).to eq(0)
  end

  it "compares the plan's currency with the rate card's new one" do
    create_card_during { RateCards::UpdateService.call!(rate_card: RateCard.find(rate_card.id), params: {currency: "USD"}) }

    expect(result.error.messages).to eq(currency: ["currency_does_not_match"])
    expect(PlanRateCard.count).to eq(0)
  end

  it "answers not found when the rate card is deleted" do
    create_card_during { RateCards::DestroyService.call!(rate_card: RateCard.find(rate_card.id)) }

    expect(result.error).to be_a(BaseService::NotFoundFailure)
    expect(result.error.resource).to eq("rate_card")
    expect(PlanRateCard.count).to eq(0)
  end
end
