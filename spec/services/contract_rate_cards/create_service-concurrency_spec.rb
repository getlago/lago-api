# frozen_string_literal: true

require "rails_helper"

RSpec.describe ContractRateCards::CreateService, transaction: false do
  subject(:result) { described_class.call(contract:, params: {rate_card_code: rate_card.code, units: "10"}) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:, currency: "EUR") }
  let(:contract) { create(:contract, :pending, organization:, customer:) }
  let(:rate_card) { create(:rate_card, organization:, currency: "EUR") }
  let(:locked) { Queue.new }
  let(:release) { Queue.new }

  before { [contract, rate_card] }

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

  it "compares the contract's currency with the rate card's new one" do
    call_during { RateCards::UpdateService.call!(rate_card: RateCard.find(rate_card.id), params: {currency: "USD"}) }

    expect(result.error.messages).to eq(currency: ["currency_does_not_match"])
    expect(ContractRateCard.count).to eq(0)
  end

  it "answers not found when the rate card is deleted" do
    call_during { RateCards::DestroyService.call!(rate_card: RateCard.find(rate_card.id)) }

    expect(result.error).to be_a(BaseService::NotFoundFailure)
    expect(result.error.resource).to eq("rate_card")
    expect(ContractRateCard.count).to eq(0)
  end
end
