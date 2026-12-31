# frozen_string_literal: true

require "rails_helper"

RSpec.describe ProductFilters::DestroyService, transaction: false do
  subject(:result) { described_class.call(product_filter:) }

  let(:organization) { create(:organization) }
  let(:catalog_plan) { create(:catalog_plan, organization:, currency: "EUR") }
  let(:product_filter) { create(:product_filter, organization:) }
  let(:rate_card) { create(:rate_card, organization:, product: product_filter.product, product_filter:, currency: "EUR") }
  let(:rate) { create(:rate_card_rate, organization:, rate_card:) }
  let(:locked) { Queue.new }
  let(:release) { Queue.new }

  before { [catalog_plan, rate] }

  around { |example| Timeout.timeout(30) { example.run } }

  after { release << true }

  # Runs the block in another transaction, which goes on once the service waits for the rate card.
  def call_during(before_commit: -> {})
    holder = in_thread do
      ActiveRecord::Base.transaction do
        yield
        locked << true
        release.pop
        before_commit.call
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

  def attach_card(card)
    PlanRateCards::CreateService.call!(
      catalog_plan: CatalogPlan.find(catalog_plan.id), params: {rate_card_code: card.code, units: "10"}
    )
  end

  it "keeps the filter and its card when the card is added to a plan" do
    call_during { attach_card(rate_card) }

    expect(result.error.messages).to eq(product_filter: ["attached_to_plan_or_subscription"])
    expect([product_filter, rate_card, rate].map { it.reload.discarded? }).to all(be(false))
  end

  context "when another card of its product is added to a plan" do
    let(:other_card) { create(:rate_card, organization:, product: product_filter.product, currency: "EUR") }

    before { other_card }

    it "keeps the filter, as when that card is already in the plan" do
      call_during { attach_card(other_card) }

      expect(result.error.messages).to eq(product_filter: ["attached_to_plan_or_subscription"])
      expect(product_filter.reload).not_to be_discarded
    end
  end

  # Deleting a card locks it, then its rates: the opposite order here would deadlock.
  it "waits for the card before locking its rates" do
    call_during(before_commit: -> { RateCardRate.lock("FOR UPDATE NOWAIT").find(rate.id) }) { RateCard.lock.find(rate_card.id) }

    expect(result).to be_success
    expect([product_filter, rate_card, rate].map { it.reload.discarded? }).to all(be(true))
  end
end
