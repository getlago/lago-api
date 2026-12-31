# frozen_string_literal: true

require "rails_helper"

RSpec.describe ProductCategories::DestroyService, transaction: false do
  subject(:result) { described_class.call(product_category:) }

  let(:organization) { create(:organization) }
  let(:catalog_plan) { create(:catalog_plan, organization:, currency: "EUR") }
  let(:product_category) { create(:product_category, organization:) }
  let(:product) { create(:product, :fixed, organization:, product_category:) }
  let(:rate_card) { create(:rate_card, organization:, product:, currency: "EUR") }
  let(:rate) { create(:rate_card_rate, organization:, rate_card:) }
  let(:locked) { Queue.new }
  let(:release) { Queue.new }

  before { [catalog_plan, rate] }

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

  it "keeps the category and its card when the card is added to a plan" do
    call_during { attach_card }

    expect(result.error.messages).to eq(product_category: ["attached_to_plan_or_subscription"])
    expect([product_category, rate_card, rate].map { it.reload.discarded? }).to all(be(false))
  end
end
