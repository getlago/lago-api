# frozen_string_literal: true

# The same adjustments of a subscription fee, for each service that computes its amounts.
# The host group defines `adjusted_subscription_fee`: the fee the service returns for `adjustment`,
# whose keys are the ones the client gave among :units, :unit_amount (in currency units) and :invoice_display_name.
# A service that starts from a stored fee gives it `stored_fee_attributes`.
# The parameters are the values on which the services differ today for these inputs.
RSpec.shared_examples "an adjusted subscription fee" do |precise_amount_for_units:, omitted_display_name:, display_name_only:|
  # 5007 cents / 30 days * 6 days = 1001.4 cents, billed as 1001.
  let(:stored_fee_attributes) do
    {
      invoice_display_name: "Old name",
      units: 1,
      amount_cents: 1001,
      precise_amount_cents: BigDecimal("1001.4"),
      unit_amount_cents: 1001,
      precise_unit_amount: BigDecimal("10.01")
    }
  end

  context "with units only" do
    let(:adjustment) { {units: 2.5, invoice_display_name: "New name"} }

    # The precise amount of the draft refresh multiplies the unrounded prorated amount instead.
    it "bills the units times the rounded unit amount, rounded half up" do
      expect(adjusted_subscription_fee).to have_attributes(
        invoice_display_name: "New name",
        units: 2.5,
        unit_amount_cents: 1001,
        precise_unit_amount: BigDecimal("10.01"), # 1001 / 100
        amount_cents: 2503, # 2.5 * 1001 = 2502.5
        precise_amount_cents: BigDecimal(precise_amount_for_units)
      )
    end
  end

  context "with units and a unit amount in whole cents, without a display name" do
    let(:adjustment) { {units: 3, unit_amount: "20"} }

    it "multiplies the given unit amount" do
      expect(adjusted_subscription_fee).to have_attributes(
        invoice_display_name: omitted_display_name,
        units: 3,
        unit_amount_cents: 2000,
        precise_unit_amount: 20,
        amount_cents: 6000, # 3 * 2000
        precise_amount_cents: 6000
      )
    end
  end

  context "with units and a unit amount that does not fit a whole cent" do
    let(:adjustment) { {units: 5, unit_amount: "12.345", invoice_display_name: "New name"} }

    it "multiplies the unrounded unit amount and rounds the total half up" do
      expect(adjusted_subscription_fee).to have_attributes(
        invoice_display_name: "New name",
        units: 5,
        unit_amount_cents: 1235, # 1234.5 rounded half up
        precise_unit_amount: BigDecimal("12.345"),
        amount_cents: 6173, # 5 * 1234.5 = 6172.5, and not 5 * 1235 = 6175
        precise_amount_cents: BigDecimal("6172.5")
      )
    end
  end

  context "with a display name only" do
    let(:adjustment) { {invoice_display_name: "New name"} }

    it "renames the fee and returns the expected units and amounts" do
      expect(adjusted_subscription_fee).to have_attributes(
        invoice_display_name: "New name",
        units: display_name_only.fetch(:units),
        unit_amount_cents: display_name_only.fetch(:unit_amount_cents),
        precise_unit_amount: BigDecimal(display_name_only.fetch(:precise_unit_amount)),
        amount_cents: display_name_only.fetch(:amount_cents),
        precise_amount_cents: BigDecimal(display_name_only.fetch(:precise_amount_cents))
      )
    end
  end
end
