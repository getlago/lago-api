# frozen_string_literal: true

require "rails_helper"

RSpec.describe Webhooks::ContractRateCards::UpdatedService do
  subject(:webhook_service) { described_class.new(object: contract_rate_card) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:contract) { create(:contract, organization:, customer:, external_id: "contract-123") }
  let(:rate_card) { create(:rate_card, organization:, code: "api_usage", product: create(:product, organization:, code: "api")) }
  let(:contract_rate_card) do
    create(
      :contract_rate_card,
      organization:,
      contract:,
      rate_card:,
      units: 2.5,
      effective_date: Date.new(2026, 1, 2),
      billing_anchor_date: Date.new(2026, 1, 3)
    )
  end
  let(:phase) { create(:rate_phase, :contract_level, contract_rate_card:, code: "monthly", position: 1) }
  let(:scheduled_at) { (Time.current.beginning_of_month + 1.month).change(day: 5) }

  around { |example| travel_to(Time.utc(2026, 11, 15)) { example.run } }

  before do
    allow(organization).to receive(:product_catalog_enabled?).and_return(true)
    phase
    contract_rate_card.terms.first.update!(units: 4)
    contract_rate_card.update!(
      billing_scope: "segment",
      effective_date: Date.new(2026, 2, 4),
      next_billing_at: Time.zone.parse("2026-03-06T07:08:09Z"),
      billing_anchor_date: Date.new(2026, 2, 5)
    )
    create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 2, 1))
    create(:contract_rate_card_term, organization:, contract_rate_card:, units: 7, effective_date: Time.current.to_date,
      created_at: Time.current, application_timing: :next_billing_cycle)
  end

  describe ".call" do
    it "creates a webhook with every serialized updated contract rate card field" do
      webhook_service.call

      expect(Webhook.order(created_at: :desc).first.payload).to eq(
        "webhook_type" => "contract_rate_card.updated",
        "object_type" => "contract_rate_card",
        "organization_id" => organization.id,
        "contract_rate_card" => {
          "lago_id" => contract_rate_card.id,
          "external_contract_id" => "contract-123",
          "rate_card_code" => "api_usage",
          "product_code" => "api",
          "product_filter_code" => nil,
          "units" => "4.0",
          "scheduled_units" => "7.0",
          "scheduled_units_effective_at" => scheduled_at.iso8601,
          "effective_date" => "2026-02-04",
          "billing_anchor_date" => "2026-02-05",
          "billing_scope" => "segment",
          "next_billing_at" => "2026-03-06T07:08:09Z",
          "created_at" => contract_rate_card.created_at.iso8601,
          "updated_at" => contract_rate_card.updated_at.iso8601,
          "deleted_at" => nil
        }
      )
    end
  end
end
