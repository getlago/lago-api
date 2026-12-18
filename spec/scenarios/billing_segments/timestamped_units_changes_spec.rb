# frozen_string_literal: true

require "rails_helper"

describe "Billing timestamped contract units changes" do
  let(:organization) { create(:organization, webhook_url: nil, feature_flags: ["product_catalog"]) }
  let(:customer) { create(:customer, organization:, timezone: "UTC", currency: "EUR", invoice_grace_period: grace_period) }
  let(:product) { create(:product, :fixed, organization:) }
  let(:timing) { "arrears" }
  let(:proration) { true }
  let(:billing_scope) { "segment" }
  let(:grace_period) { 0 }
  let(:rate_card) { create(:rate_card, organization:, product:, currency: "EUR", billing_timing: timing, proration:) }
  let(:contract) { create(:contract, :pending, organization:, customer:, started_at: Time.utc(2026, 9, 1)) }
  let(:contract_rate_card) do
    create(:contract_rate_card, organization:, contract:, rate_card:, units: 8, billing_scope:,
      effective_date: Date.new(2026, 9, 1), billing_anchor_date: Date.new(2026, 9, 1))
  end
  let(:rate_model) { "standard" }
  let(:rate_properties) { {"amount" => "30"} }
  let(:future_rate) { nil }
  let(:first_price_at) { Time.utc(2026, 9, 1) }

  before do
    stub_pdf_generation
    create(:rate_card_rate, organization:, rate_card:, effective_from: first_price_at, rate_model:, rate_properties:)
    future_rate
    contract_rate_card
    travel_to(Time.utc(2026, 9, 1)) do
      perform_enqueued_jobs { Clock::ActivateContractsJob.perform_now }
    end
  end

  def change_units(units, at:, mode: "now", process: true)
    travel_to(at, with_usec: true) do
      perform_enqueued_jobs do
        put_with_token(organization, "/api/v2/contracts/#{contract.external_id}/applied_rate_cards/#{rate_card.code}",
          {applied_rate_card: {units:, apply_units: mode}})
        expect(response).to have_http_status(:success)
      end
    end
    bill_at(at + 1.minute) if process
  end

  def bill_at(timestamp)
    travel_to(timestamp) { perform_enqueued_jobs { Clock::ScheduleBillingOperationsJob.perform_now } }
  end

  context "when the only price starts in the future" do
    let(:first_price_at) { Time.utc(2026, 9, 20) }
    let(:timing) { "advance" }

    it "still returns the current units after the pending price is deleted" do
      change_units(10, at: Time.utc(2026, 9, 10), mode: "next_billing_cycle")
      travel_to(Time.utc(2026, 9, 12)) do
        perform_enqueued_jobs do
          delete_with_token(organization, "/api/v2/rate_cards/#{rate_card.code}/rates/#{rate_card.rates.sole.code}")
          expect(response).to have_http_status(:success)
        end
        get_with_token(organization, "/api/v2/contracts/#{contract.external_id}/applied_rate_cards/#{rate_card.code}")
        expect(response).to have_http_status(:success)
        expect(json[:applied_rate_card]).to include(units: "8.0", scheduled_units_effective_at: nil)
      end
    end
  end

  it "weights an arrears decrease from the exact instant, including part of a day" do
    change_units(5, at: Time.utc(2026, 9, 16, 12))
    bill_at(Time.utc(2026, 10, 1))

    expect(customer.invoices.sole.total_amount_cents).to eq(19_650) # (8 × 15.5/30 + 5 × 14.5/30) × 3000.
    expect(customer.invoices.sole.fees.sole.amount_details).to eq({})
    close = contract_rate_card.billing_operations.find_by!(action_type: "close_fixed_arrears")
    expect(close.segments.sole.units_intervals.pluck("units")).to eq(["8.0", "5.0"])
  end

  it "retains several changes on the same day" do
    change_units(5, at: Time.utc(2026, 9, 16, 6))
    change_units(8, at: Time.utc(2026, 9, 16, 18))
    bill_at(Time.utc(2026, 10, 1))

    expect(customer.invoices.sole.total_amount_cents).to eq(23_850) # (8 × 29.5/30 + 5 × 0.5/30) × 3000.
    expect(contract_rate_card.reload.units_changes.size).to eq(2)
    expect(contract_rate_card.terms.count).to eq(1)
  end

  it "retains exact arrears history when the clock processes several changes together" do
    first_change = Time.utc(2026, 9, 16, 6, 0, 0, 123456)
    second_change = Time.utc(2026, 9, 16, 18, 0, 0, 123456)
    change_units(5, at: first_change, process: false)
    change_units(8, at: second_change, process: false)

    expect(customer.invoices).to be_empty
    expect(contract_rate_card.billing_operations.pending.where(action_type: "reconcile_advance_coverage").count).to eq(2)
    bill_at(Time.utc(2026, 10, 1))

    expect(customer.invoices.sole.total_amount_cents).to eq(23_850) # 8 × 3000 minus 3 × 3000 × 0.5/30.
    expect(contract_rate_card.reload.units_changes.pluck(:billing_at, :units))
      .to eq([[first_change, 5], [second_change, 8]])
    expect(contract_rate_card.billing_operations.pending).to be_empty
    expect(contract_rate_card.next_billing_at).to eq(Time.utc(2026, 11, 1))
  end

  it "replaces an unbilled next-period change and leaves the current period untouched" do
    change_units(5, at: Time.utc(2026, 9, 10), mode: "next_billing_cycle")
    change_units(7, at: Time.utc(2026, 9, 20), mode: "next_billing_cycle")
    bill_at(Time.utc(2026, 10, 1))
    bill_at(Time.utc(2026, 11, 1))

    expect(customer.invoices.order(:created_at, :id).pluck(:total_amount_cents)).to eq([24_000, 21_000])
    expect(contract_rate_card.reload.terms.count).to eq(2)
  end

  it "preserves a scheduled change when units change immediately" do
    change_units(5, at: Time.utc(2026, 9, 10), mode: "next_billing_cycle", process: false)
    change_units(10, at: Time.utc(2026, 9, 20), process: false)
    bill_at(Time.utc(2026, 10, 1))
    bill_at(Time.utc(2026, 11, 1))

    expect(customer.invoices.order(:created_at, :id).pluck(:total_amount_cents)).to eq([26_200, 15_000])
    # September: (8 × 19/30 + 10 × 11/30) × 3000; October: scheduled 5 × 3000.
    expect(contract_rate_card.reload.terms.find_by!(effective_date: Date.new(2026, 9, 10)).units).to eq(5)
  end

  shared_examples "scheduled units at a new price boundary" do |expected_total|
    it "uses the scheduled quantity when a later rate adds an earlier boundary" do
      change_units(5, at: Time.utc(2026, 9, 10), mode: "next_billing_cycle")
      travel_to(Time.utc(2026, 9, 13)) do
        perform_enqueued_jobs do
          post_with_token(organization, "/api/v2/rate_cards/#{rate_card.code}/rates",
            {rate: {code: "new_price", effective_from: "2026-09-20T00:00:00Z", rate_model: "standard",
                    billing_interval_unit: "month", rate_properties: {amount: "30"}}})
          expect(response).to have_http_status(:success)
        end
        get_with_token(organization, "/api/v2/contracts/#{contract.external_id}/applied_rate_cards/#{rate_card.code}")
        expect(response.parsed_body.fetch("applied_rate_card")).to include(
          "units" => "8.0", "scheduled_units" => "5.0", "scheduled_units_effective_at" => "2026-09-20T00:00:00.000000Z"
        )
      end
      bill_at(Time.utc(2026, 9, 20))
      bill_at(Time.utc(2026, 10, 1))

      expect(customer.invoices.sum(:total_amount_cents)).to eq(expected_total)
      expect(customer.invoices.joins(:fees).where(fees: {rate_card_rate_id: rate_card.rates.find_by!(code: "new_price").id})
        .flat_map(&:fees).map(&:units)).to eq([5])
      expect(contract_rate_card.reload.units_changes).to be_empty
    end
  end

  include_examples "scheduled units at a new price boundary", 20_700 # (8 × 19/30 + 5 × 11/30) × 3000.

  context "with graduated pricing" do
    let(:rate_model) { "graduated" }
    let(:rate_properties) do
      {"graduated_ranges" => [
        {"from_value" => 0, "to_value" => 5, "per_unit_amount" => "30", "flat_amount" => "0"},
        {"from_value" => 6, "to_value" => nil, "per_unit_amount" => "10", "flat_amount" => "0"}
      ]}
    end

    it "applies tiers once to the weighted units" do
      change_units(4, at: Time.utc(2026, 9, 16))
      bill_at(Time.utc(2026, 10, 1))

      expect(customer.invoices.sole.total_amount_cents).to eq(16_000) # Weighted units = (8 + 4)/2 = 6; 5 × 3000 + 1 × 1000.
    end
  end

  context "when paid in advance" do
    let(:timing) { "advance" }

    include_examples "scheduled units at a new price boundary", 39_000 # September remains prepaid at 24000; October bills 5 × 3000.

    context "when the contract ends before an increase is billed" do
      let(:rate_properties) { {"amount" => "10"} }

      it "charges only through termination even if the renewal was already billed" do
        change_units(10, at: Time.utc(2026, 9, 11), process: false)
        expect(customer.invoices.sole.total_amount_cents).to eq(8_000)

        terminated_at = Time.utc(2026, 9, 21)
        travel_to(terminated_at) do
          perform_enqueued_jobs { delete_with_token(organization, "/api/v2/contracts/#{contract.external_id}") }
          expect(response).to have_http_status(:success)
        end
        bill_at(terminated_at + 1.hour)

        # The original 8 units stay billed. The extra 2 units cover 10 of the 30 days.
        expect(customer.invoices.pluck(:total_amount_cents)).to match_array([8_000, 667])
        change = contract_rate_card.units_changes.sole
        expect(change).to have_attributes(cancelled_at: terminated_at, invoice_id: nil, coverage_ended_at: Time.utc(2026, 10, 1))
        expect(change.segments.sole.ended_at).to eq(Time.utc(2026, 10, 1))

        replacement = contract_rate_card.billing_operations.where(action_type: "reconcile_advance_coverage", reason: :contract_termination).sole
        expect(replacement).to have_attributes(billing_at: change.billing_at, coverage_ended_at: terminated_at)
        expect(replacement.invoice.total_amount_cents).to eq(667)
        expect(replacement.segments.sole).to have_attributes(ended_at: terminated_at, units: 10, prepaid_units: 8)
      end
    end

    it "defers reconciliation to the clock and retains prepaid coverage across queued changes" do
      change_units(10, at: Time.utc(2026, 9, 10, 0, 0, 0, 123456), process: false)
      change_units(5, at: Time.utc(2026, 9, 20), process: false)
      change_units(10, at: Time.utc(2026, 9, 25), process: false)

      expect(customer.invoices.pluck(:total_amount_cents)).to eq([24_000])
      expect(contract_rate_card.billing_operations.pending.where(action_type: "reconcile_advance_coverage").count).to eq(3)
      bill_at(Time.utc(2026, 10, 1))
      bill_at(Time.utc(2026, 10, 1, 1))

      expect(customer.invoices.pluck(:total_amount_cents)).to match_array([24_000, 4_200, 30_000])
      # September increase: 2 × 3000 × (21 days minus 0.123456 seconds)/30 days; October: 10 × 3000.
      expect(customer.credit_notes).to be_empty
      expect(contract_rate_card.reload.units_changes.pluck(:units)).to eq([10, 5, 10])
    end

    context "with a rate change inside the period" do
      let(:future_rate) do
        create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 9, 20),
          rate_properties: {"amount" => "60"})
      end

      context "with cycle billing scope" do
        let(:billing_scope) { "cycle" }

        context "with a scheduled increase before the first invoice" do
          let(:contract_rate_card) do
            super().tap do |card|
              create(:contract_rate_card_term, organization:, contract_rate_card: card,
                units: 12, effective_date: Date.new(2026, 9, 1), application_timing: :next_billing_cycle)
            end
          end

          it "retains quantities for unchanged prepaid windows across later adjustments" do
            change_units(10, at: Time.utc(2026, 9, 10))
            change_units(11, at: Time.utc(2026, 9, 11))

            expect(customer.invoices.order(:created_at, :id).pluck(:total_amount_cents)).to eq([41_600, 2_000, 900])
            expect(contract_rate_card.units_changes.order(:billing_at).first.segments.pluck(:units)).to eq([10, 12])
          end
        end

        it "bills a scheduled increase once from the boundary inside prepaid coverage" do
          change_units(10, at: Time.utc(2026, 9, 10), mode: "next_billing_cycle")
          bill_at(Time.utc(2026, 9, 19))
          expect(customer.invoices.pluck(:total_amount_cents)).to eq([32_800])

          2.times { bill_at(Time.utc(2026, 9, 22)) }
          expect(contract_rate_card.units_changes.sole).to have_attributes(billing_at: Time.utc(2026, 9, 20))
          expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 10, 1))
          bill_at(Time.utc(2026, 10, 1))

          # September adjustment: 2 extra seats × 6000 cents × 11/30 days. October renews all 10 seats.
          expect(customer.invoices.pluck(:total_amount_cents)).to match_array([32_800, 4_400, 60_000])
        end

        it "uses an earlier price boundary added after the units were scheduled" do
          change_units(10, at: Time.utc(2026, 9, 10), mode: "next_billing_cycle")
          travel_to(Time.utc(2026, 9, 12)) do
            perform_enqueued_jobs do
              post_with_token(organization, "/api/v2/rate_cards/#{rate_card.code}/rates",
                {rate: {code: "earlier_price", effective_from: "2026-09-15T00:00:00Z", rate_model: "standard",
                        billing_interval_unit: "month", rate_properties: {amount: "30"}}})
              expect(response).to have_http_status(:success)
            end
          end

          bill_at(Time.utc(2026, 9, 15))
          bill_at(Time.utc(2026, 9, 20))
          expect(contract_rate_card.units_changes.sole.billing_at).to eq(Time.utc(2026, 9, 15))
          # Two seats at 3000 cents for 5/30 days, then at 6000 cents for 11/30 days.
          expect(customer.invoices.pluck(:total_amount_cents)).to match_array([32_800, 5_400])
        end

        context "when a pending rate is deleted between two increases" do
          let(:future_rate) do
            create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 9, 20), rate_properties:)
          end

          it "charges only the units still missing from each prepaid window" do
            change_units(5, at: Time.utc(2026, 9, 5), mode: "next_billing_cycle")
            change_units(10, at: Time.utc(2026, 9, 10))
            travel_to(Time.utc(2026, 9, 11)) do
              perform_enqueued_jobs do
                delete_with_token(organization, "/api/v2/rate_cards/#{rate_card.code}/rates/#{future_rate.code}")
                expect(response).to have_http_status(:success)
              end
            end
            change_units(11, at: Time.utc(2026, 9, 12))

            # At €1 per unit per day, buy 1 for 8 days and 3 for the remaining 11 days.
            adjustment = contract_rate_card.units_changes.find_by!(billing_at: Time.utc(2026, 9, 12))
            expect(adjustment.segments.pluck(:started_at, :ended_at, :prepaid_units)).to eq([
              [Time.utc(2026, 9, 12), Time.utc(2026, 9, 20), 10],
              [Time.utc(2026, 9, 20), Time.utc(2026, 10, 1), 8]
            ])
            expect(adjustment.invoice.fees.pluck(:units, :amount_cents)).to contain_exactly([1, 800], [3, 3_300])
            expect(customer.invoices.pluck(:total_amount_cents)).to match_array([24_000, 2_000, 4_100])

            travel_to(Time.utc(2026, 9, 13)) do
              get_with_token(organization, "/api/v2/contracts/#{contract.external_id}/current_usage", {apply_taxes: false})
              expect(response).to have_http_status(:success)
              expect(json.dig(:current_usage, :amount_cents)).to eq(30_100)
            end

            bill_at(Time.utc(2026, 10, 1))
            expect(customer.invoices.pluck(:total_amount_cents)).to match_array([24_000, 2_000, 4_100, 15_000])
          end
        end

        it "drops the old boundary when its pending price is deleted" do
          change_units(10, at: Time.utc(2026, 9, 10), mode: "next_billing_cycle")
          travel_to(Time.utc(2026, 9, 12)) do
            perform_enqueued_jobs do
              delete_with_token(organization, "/api/v2/rate_cards/#{rate_card.code}/rates/#{future_rate.code}")
              expect(response).to have_http_status(:success)
            end
          end

          bill_at(Time.utc(2026, 9, 20))
          expect(customer.invoices.pluck(:total_amount_cents)).to eq([32_800])
          bill_at(Time.utc(2026, 10, 1))
          expect(customer.invoices.pluck(:total_amount_cents)).to match_array([32_800, 30_000])
        end

        it "keeps seats already prepaid by an earlier increase" do
          change_units(11, at: Time.utc(2026, 9, 5))
          change_units(5, at: Time.utc(2026, 9, 7))
          change_units(10, at: Time.utc(2026, 9, 10), mode: "next_billing_cycle")

          expect { bill_at(Time.utc(2026, 9, 20)) }.not_to change { customer.invoices.count }
          expect(contract_rate_card.units_changes.where(billing_at: Time.utc(2026, 9, 20))).to be_empty
        end

        it "waits for the scheduled increase when an immediate decrease arrives first" do
          change_units(10, at: Time.utc(2026, 9, 10), mode: "next_billing_cycle")
          change_units(5, at: Time.utc(2026, 9, 12))
          expect(customer.invoices.pluck(:total_amount_cents)).to eq([32_800])

          bill_at(Time.utc(2026, 9, 20))
          # The renewal covered 8 seats. Two extra seats × 6000 cents × 11/30 days.
          expect(customer.invoices.pluck(:total_amount_cents)).to match_array([32_800, 4_400])
        end

        it "accounts for the scheduled increase before a later immediate increase when the clock is late" do
          change_units(10, at: Time.utc(2026, 9, 10), mode: "next_billing_cycle")
          change_units(11, at: Time.utc(2026, 9, 25))
          bill_at(Time.utc(2026, 9, 26))

          # Two seats for 11/30 days, followed by one more for 6/30 days, each at 6000 cents.
          expect(customer.invoices.pluck(:total_amount_cents)).to match_array([32_800, 4_400, 1_200])
        end

        it "adjusts each remaining prepaid window without moving the periodic clock" do
          change_units(10, at: Time.utc(2026, 9, 10))

          expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 10, 1))
          expect(customer.invoices.order(:created_at, :id).pluck(:total_amount_cents)).to eq([32_800, 6_400])
          # Renewal: 8 units at each price. Adjustment: 2 × 3000 × 10/30 + 2 × 6000 × 11/30.
          adjustment = contract_rate_card.units_changes.sole
          expect(adjustment.segments.pluck(:units, :prepaid_units)).to eq([[10, 8], [10, 8]])
        end
      end

      it "prices additional units at each rate without charging the same coverage twice" do
        change_units(10, at: Time.utc(2026, 9, 10))

        expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 9, 20))
        bill_at(Time.utc(2026, 9, 20))
        bill_at(Time.utc(2026, 9, 20, 1))

        expect(customer.invoices.order(:created_at, :id).pluck(:total_amount_cents)).to eq([15_200, 2_000, 22_000])
        # First coverage: 8 × 3000 × 19/30; increase: 2 × 3000 × 10/30; later coverage: 10 × 6000 × 11/30.
        expect(contract_rate_card.billing_operations.find_by!(action_type: "reconcile_advance_coverage")
          .segments.sole.ended_at.iso8601(6)).to eq("2026-09-20T00:00:00.000000Z")
      end
    end

    it "does not charge again for 8 to 5 to 8" do
      original_cursor = contract_rate_card.reload.next_billing_at
      change_units(5, at: Time.utc(2026, 9, 10, 12))
      change_units(8, at: Time.utc(2026, 9, 20, 12))

      expect(customer.invoices.pluck(:total_amount_cents)).to eq([24_000])
      expect(customer.credit_notes).to be_empty
      expect(contract_rate_card.reload.next_billing_at).to eq(original_cursor)
      expect(contract_rate_card.billing_operations.where(action_type: "reconcile_advance_coverage").pending).to be_empty
    end

    it "keeps additional coverage after a later decrease" do
      change_units(10, at: Time.utc(2026, 9, 10))
      change_units(5, at: Time.utc(2026, 9, 20))
      change_units(10, at: Time.utc(2026, 9, 25))

      expect(customer.invoices.order(:created_at, :id).pluck(:total_amount_cents)).to eq([24_000, 4_200])
      # Additional coverage bought on September 10: 2 × 3000 × 21/30. It is still owned on September 25.
    end

    it "charges only additional prepaid coverage and uses the new units at renewal" do
      change_units(10, at: Time.utc(2026, 9, 16, 12))
      bill_at(Time.utc(2026, 10, 1))
      bill_at(Time.utc(2026, 10, 1, 1))

      expect(customer.invoices.order(:created_at, :id).pluck(:total_amount_cents)).to eq([24_000, 2_900, 30_000])
      # Top-up: (10 - 8) × 3000 × 14.5/30. Repeating the clock does not repeat it.
    end

    it "charges the decreased quantity next period without crediting the current period" do
      change_units(5, at: Time.utc(2026, 9, 16, 12))
      bill_at(Time.utc(2026, 10, 1))

      expect(customer.invoices.order(:created_at, :id).pluck(:total_amount_cents)).to eq([24_000, 15_000])
    end

    it "does not apply next-period changes early" do
      change_units(10, at: Time.utc(2026, 9, 16, 12), mode: "next_billing_cycle")
      expect(customer.invoices.pluck(:total_amount_cents)).to eq([24_000])

      bill_at(Time.utc(2026, 10, 1))
      expect(customer.invoices.order(:created_at, :id).pluck(:total_amount_cents)).to eq([24_000, 30_000])
    end

    it "keeps scheduled units after an immediate increase" do
      change_units(5, at: Time.utc(2026, 9, 10), mode: "next_billing_cycle", process: false)
      change_units(10, at: Time.utc(2026, 9, 20), process: false)
      bill_at(Time.utc(2026, 10, 1))

      expect(customer.invoices.pluck(:total_amount_cents)).to match_array([24_000, 2_200, 15_000])
      # September: 8 × 3000 plus 2 × 3000 × 11/30; October: scheduled 5 × 3000.
    end

    it "consolidates a due renewal and its same-day adjustment" do
      change_units(10, at: Time.utc(2026, 10, 1, 12))
      bill_at(Time.utc(2026, 10, 1, 13))

      expect(customer.invoices.order(:created_at, :id).pluck(:total_amount_cents)).to eq([24_000, 29_903])
      expect(customer.invoices.order(:created_at, :id).last.fees.pluck(:amount_cents)).to contain_exactly(24_000, 5_903)
      # October renewal: 8 × 3000; extra 2 seats: 2 × 3000 × 30.5/31, rounded once.
    end

    context "without proration" do
      let(:proration) { false }

      it "charges the full price only for the additional units" do
        change_units(10, at: Time.utc(2026, 9, 30, 12))

        expect(customer.invoices.order(:created_at, :id).pluck(:total_amount_cents)).to eq([24_000, 6_000]) # (10 - 8) × 3000.
      end
    end

    context "with an invoice grace period" do
      let(:grace_period) { 3 }

      it "retains exact adjustment boundaries when a draft is refreshed" do
        change_units(10, at: Time.utc(2026, 9, 16, 12, 0, 0, 123456))
        invoice = contract_rate_card.billing_operations.find_by!(action_type: "reconcile_advance_coverage").invoice
        properties = invoice.fees.sole.properties

        expect(properties.slice("from_datetime", "to_datetime")).to eq(
          "from_datetime" => "2026-09-16T12:00:00.123456Z",
          "to_datetime" => "2026-09-30T23:59:59.999999Z"
        )
        put_with_token(organization, "/api/v2/invoices/#{invoice.id}/refresh", {})

        expect(response).to have_http_status(:success)
        expect(invoice.reload.fees.sole.properties).to eq(properties)
        expect(invoice.total_amount_cents).to eq(2_900) # 2 × 3000 × (14.5 days minus 0.123456 seconds)/30 days, rounded once.
      end

      it "preserves the original renewal when its draft is refreshed after a decrease" do
        change_units(5, at: Time.utc(2026, 9, 2, 12))
        invoice = customer.invoices.sole

        expect(invoice).to be_draft
        put_with_token(organization, "/api/v2/invoices/#{invoice.id}/refresh", {})
        expect(response).to have_http_status(:success)
        expect(invoice.reload.total_amount_cents).to eq(24_000)
        expect(invoice.fees.sole.units).to eq(8)
      end
    end
  end
end
