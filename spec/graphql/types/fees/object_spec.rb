# frozen_string_literal: true

require "rails_helper"

RSpec.describe Types::Fees::Object do
  subject { described_class }

  it do
    expect(subject).to have_field(:id).of_type("ID!")

    expect(subject).to have_field(:add_on).of_type("AddOn")
    expect(subject).to have_field(:charge).of_type("Charge")
    expect(subject).to have_field(:contract).of_type("Contract")
    expect(subject).to have_field(:contract_rate_card).of_type("ContractAppliedRateCard")
    expect(subject).to have_field(:contract_wallet_transaction).of_type("ContractWalletTransaction")
    expect(subject).to have_field(:currency).of_type("CurrencyEnum!")
    expect(subject).to have_field(:description).of_type("String")
    expect(subject).to have_field(:grouped_by).of_type("JSON!")
    expect(subject).to have_field(:fixed_charge).of_type("FixedCharge")
    expect(subject).to have_field(:invoice_display_name).of_type("String")
    expect(subject).to have_field(:invoice_id).of_type("ID")
    expect(subject).to have_field(:invoice_is_regeneration).of_type("Boolean!")
    expect(subject).to have_field(:invoice_name).of_type("String")
    expect(subject).to have_field(:product).of_type("Product")
    expect(subject).to have_field(:product_filter).of_type("ProductFilter")
    expect(subject).to have_field(:rate_card_rate).of_type("RateCardRate")
    expect(subject).to have_field(:rate_model).of_type("RateCardRateModelEnum")
    expect(subject).to have_field(:rate_override).of_type("RateOverride")
    expect(subject).to have_field(:subscription).of_type("Subscription")
    expect(subject).to have_field(:true_up_fee).of_type("Fee")
    expect(subject).to have_field(:true_up_parent_fee).of_type("Fee")
    expect(subject).to have_field(:original_fee_id).of_type("ID")
    expect(subject).to have_field(:wallet_transaction).of_type("WalletTransaction")

    expect(subject).to have_field(:creditable_amount_cents).of_type("BigInt!")
    expect(subject).to have_field(:events_count).of_type("BigInt")
    expect(subject).to have_field(:fee_type).of_type("FeeTypesEnum!")
    expect(subject).to have_field(:offsettable_amount_cents).of_type("BigInt!")
    expect(subject).to have_field(:pay_in_advance).of_type("Boolean!")
    expect(subject).to have_field(:precise_amount_cents).of_type("Float!")
    expect(subject).to have_field(:precise_coupons_amount_cents).of_type("Float!")
    expect(subject).to have_field(:precise_total_amount_cents).of_type("Float!")
    expect(subject).to have_field(:precise_unit_amount).of_type("Float!")
    expect(subject).to have_field(:progressive_billing_credit_amount_cents).of_type("BigInt")
    expect(subject).to have_field(:sub_total_excluding_taxes_amount_cents).of_type("BigInt!")
    expect(subject).to have_field(:sub_total_excluding_taxes_precise_amount_cents).of_type("Float!")
    expect(subject).to have_field(:succeeded_at).of_type("ISO8601DateTime")
    expect(subject).to have_field(:taxes_amount_cents).of_type("BigInt!")
    expect(subject).to have_field(:taxes_precise_amount_cents).of_type("Float!")
    expect(subject).to have_field(:taxes_rate).of_type("Float")
    expect(subject).to have_field(:total_amount_cents).of_type("BigInt!")
    expect(subject).to have_field(:total_after_credits_amount_cents).of_type("BigInt")
    expect(subject).to have_field(:units).of_type("Float!")
    expect(subject).to have_field(:wallet_credit_after_tax_amount_cents).of_type("BigInt!")
    expect(subject).to have_field(:wallet_credit_before_tax_amount_cents).of_type("BigInt!")

    expect(subject).to have_field(:applied_taxes).of_type("[FeeAppliedTax!]")

    expect(subject).to have_field(:amount_details).of_type("FeeAmountDetails")

    expect(subject).to have_field(:adjusted_fee).of_type("Boolean!")
    expect(subject).to have_field(:adjusted_fee_type).of_type("AdjustedFeeTypeEnum")

    expect(subject).to have_field(:charge_filter).of_type("ChargeFilter")
    expect(subject).to have_field(:presentation_breakdowns).of_type("[PresentationBreakdownUsage!]")
    expect(subject).to have_field(:pricing_unit_usage).of_type("PricingUnitUsage")
    expect(subject).to have_field(:properties).of_type("FeeProperties")
  end

  describe "contract provenance" do
    let(:organization) { create(:organization, feature_flags: ["product_catalog"]) }
    let(:customer) { create(:customer, organization:) }
    let(:invoice) { create(:invoice, organization:, customer:) }

    context "when the fee comes from a contract product" do
      let(:contract) { create(:contract, organization:, customer:) }
      let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:) }
      let(:rate_card_rate) { create(:rate_card_rate, organization:, rate_card: contract_rate_card.rate_card) }
      let(:fee) do
        create(:fee, invoice:, subscription: nil, fee_type: :product,
          invoiceable: contract_rate_card.rate_card.product, contract:, contract_rate_card:, rate_card_rate:)
      end

      it "resolves the contract and rate card" do
        expect(run_graphql_field("Fee.contract", fee)).to eq(contract)
        expect(run_graphql_field("Fee.contractRateCard", fee)).to eq(contract_rate_card)
      end

      it "resolves the product, its filter and the rate" do
        expect(run_graphql_field("Fee.product", fee)).to eq(contract_rate_card.rate_card.product)
        expect(run_graphql_field("Fee.productFilter", fee)).to be_nil
        expect(run_graphql_field("Fee.rateCardRate", fee)).to eq(rate_card_rate)
        expect(run_graphql_field("Fee.rateOverride", fee)).to be_nil
        expect(run_graphql_field("Fee.rateModel", fee)).to eq("standard")
      end

      context "when the rate is overridden" do
        let(:rate_override) do
          create(:rate_override, organization:, rate_model: "package", rate_properties: {"amount" => "10", "package_size" => 10, "free_units" => 0})
        end
        let(:fee) do
          create(:fee, invoice:, subscription: nil, fee_type: :product,
            invoiceable: contract_rate_card.rate_card.product, contract:, contract_rate_card:, rate_card_rate:, rate_override:)
        end

        it "takes the rate model of the override" do
          expect(run_graphql_field("Fee.rateOverride", fee)).to eq(rate_override)
          expect(run_graphql_field("Fee.rateModel", fee)).to eq("package")
        end
      end

      context "when the fee has a filter" do
        let(:product_filter) { create(:product_filter, organization:, product: contract_rate_card.rate_card.product) }
        let(:fee) do
          create(:fee, invoice:, subscription: nil, fee_type: :product,
            invoiceable: contract_rate_card.rate_card.product, contract:, contract_rate_card:, rate_card_rate:, product_filter:)
        end

        it "returns it" do
          expect(run_graphql_field("Fee.productFilter", fee)).to eq(product_filter)
        end
      end

      context "when the fee is the true-up of a filtered fee" do
        let(:product_filter) { create(:product_filter, organization:, product: contract_rate_card.rate_card.product) }
        let(:parent_fee) do
          create(:fee, invoice:, subscription: nil, fee_type: :product,
            invoiceable: contract_rate_card.rate_card.product, contract:, contract_rate_card:, rate_card_rate:, product_filter:)
        end
        let(:fee) do
          create(:fee, invoice:, subscription: nil, fee_type: :product,
            invoiceable: contract_rate_card.rate_card.product, contract:, contract_rate_card:, rate_card_rate:, true_up_parent_fee: parent_fee)
        end

        it "returns no filter of its own, as REST does" do
          expect(run_graphql_field("Fee.productFilter", fee)).to be_nil
          expect(run_graphql_field("Fee.productFilter", parent_fee)).to eq(product_filter)
        end
      end
    end

    context "when the fee comes from a legacy subscription" do
      let(:subscription) { create(:subscription, customer:, organization:) }
      let(:fee) { create(:fee, invoice:, subscription:, organization:) }

      it "returns nil for contract provenance" do
        expect(run_graphql_field("Fee.contract", fee)).to be_nil
        expect(run_graphql_field("Fee.contractRateCard", fee)).to be_nil
        expect(run_graphql_field("Fee.product", fee)).to be_nil
        expect(run_graphql_field("Fee.productFilter", fee)).to be_nil
        expect(run_graphql_field("Fee.rateModel", fee)).to be_nil
      end
    end
  end

  describe "#wallet_transaction" do
    subject { run_graphql_field("Fee.walletTransaction", fee) }

    context "when fee is a credit" do
      let(:fee) { create(:credit_fee) }
      let(:wallet_transaction) { fee.invoiceable }

      it "returns the wallet transaction" do
        expect(subject).to be_present
        expect(subject).to eq(wallet_transaction)
      end
    end

    context "when fee is not a credit" do
      let(:fee) { build(:charge_fee) }

      it "returns nil" do
        expect(subject).to be_nil
      end
    end

    context "when fee is a credit purchase" do
      let(:fee) { create(:credit_purchase_fee) }

      it "returns nil" do
        expect(subject).to be_nil
      end
    end
  end

  describe "#contract_wallet_transaction" do
    subject { run_graphql_field("Fee.contractWalletTransaction", fee) }

    context "when fee is a credit purchase" do
      let(:fee) { create(:credit_purchase_fee) }

      before { fee.organization.update!(feature_flags: %w[product_catalog catalog_wallets]) }

      it "returns the purchased entry and its wallet" do
        expect(subject).to eq(fee.invoiceable)
        expect(run_graphql_field("ContractWalletTransaction.wallet", subject)).to eq(fee.invoiceable.catalog_wallet)
        expect(run_graphql_field("Fee.walletTransaction", fee)).to be_nil
      end

      context "without the catalog_wallets flag" do
        before { fee.organization.update!(feature_flags: %w[product_catalog]) }

        it "returns nil, as the contract wallet queries answer feature_unavailable" do
          expect(subject).to be_nil
        end
      end
    end

    context "when fee is not a credit purchase" do
      let(:fee) { build(:charge_fee) }

      it "returns nil" do
        expect(subject).to be_nil
      end
    end

    context "when fee is a credit" do
      let(:fee) { create(:credit_fee) }

      it "returns nil while the wallet transaction is set" do
        expect(subject).to be_nil
        expect(run_graphql_field("Fee.walletTransaction", fee)).to eq(fee.invoiceable)
      end
    end
  end

  describe "wallet credits" do
    let(:fee) do
      build(:fee, fee_type: :product, amount_cents: 10_000, taxes_amount_cents: 1_600,
        precise_wallet_coverage_before_tax_amount_cents: 2_000, precise_wallet_coverage_after_tax_amount_cents: 1_000)
    end

    it "returns both deductions, the gross fee total and the total after credits" do
      expect(run_graphql_field("Fee.walletCreditBeforeTaxAmountCents", fee)).to eq(2_000)
      expect(run_graphql_field("Fee.walletCreditAfterTaxAmountCents", fee)).to eq(1_000)
      expect(run_graphql_field("Fee.totalAmountCents", fee)).to eq(10_000 + 1_600)
      expect(run_graphql_field("Fee.totalAfterCreditsAmountCents", fee)).to eq(10_000 - 2_000 + 1_600 - 1_000)
    end

    context "when a legacy wallet paid the subscription invoice" do
      let(:invoice) { build(:invoice, invoice_type: :subscription, prepaid_credit_amount_cents: 10_000, total_amount_cents: 0) }
      let(:fee) { build(:charge_fee, invoice:, amount_cents: 10_000, taxes_amount_cents: 0) }

      it "does not attribute the invoice payment to the fee" do
        expect(run_graphql_field("Fee.walletCreditBeforeTaxAmountCents", fee)).to eq(0)
        expect(run_graphql_field("Fee.walletCreditAfterTaxAmountCents", fee)).to eq(0)
        expect(run_graphql_field("Fee.totalAfterCreditsAmountCents", fee)).to be_nil
      end
    end
  end

  describe "invoice item fields" do
    subject do
      %w[itemCode itemName itemType invoiceName].index_with { run_graphql_field("Fee.#{it}", fee) }
    end

    context "when fee is a credit purchase" do
      let(:fee) { build(:credit_purchase_fee, invoice_display_name: nil) }

      it "names the fee after its type" do
        expect(subject).to eq(
          "itemCode" => "credit_purchase",
          "itemName" => "credit_purchase",
          "itemType" => "credit_purchase",
          "invoiceName" => "credit_purchase"
        )
      end
    end
  end

  describe "#original_fee_id" do
    subject { run_graphql_field("Fee.originalFeeId", fee) }

    context "when fee has an original_fee" do
      let(:root_fee) { create(:charge_fee) }
      let(:fee) { create(:charge_fee, original_fee: root_fee) }

      it "returns the root fee's id" do
        expect(subject).to eq(root_fee.id)
      end
    end

    context "when fee has no original_fee" do
      let(:fee) { create(:charge_fee) }

      it "returns nil" do
        expect(subject).to be_nil
      end
    end
  end

  describe "#invoice_is_regeneration" do
    subject { run_graphql_field("Fee.invoiceIsRegeneration", fee) }

    context "when fee's invoice is itself a product of a prior regenerate" do
      let(:voided_invoice) { create(:invoice) }
      let(:invoice) { create(:invoice, voided_invoice_id: voided_invoice.id) }
      let(:fee) { create(:charge_fee, invoice:) }

      it "returns true" do
        expect(subject).to eq(true)
      end
    end

    context "when fee's invoice has never been regenerated" do
      let(:fee) { create(:charge_fee) }

      it "returns false" do
        expect(subject).to eq(false)
      end
    end

    context "when fee has no invoice" do
      let(:fee) { create(:charge_fee, invoice: nil) }

      it "returns false" do
        expect(subject).to eq(false)
      end
    end
  end

  describe "#presentation_breakdowns" do
    subject { run_graphql_field("Fee.presentationBreakdowns", fee) }

    context "when fee has no presentation_breakdowns" do
      let(:fee) { build(:charge_fee) }

      it "returns an empty array" do
        expect(subject).to eq([])
      end
    end

    context "when fee has a presentation_breakdown" do
      let(:charge) do
        create(:standard_charge, properties: {
          "amount" => "100",
          "presentation_group_keys" => [{"value" => "department", "options" => {"display_in_invoice" => true}}]
        })
      end
      let(:fee) do
        build(
          :charge_fee,
          charge:,
          presentation_breakdowns: [build(:presentation_breakdown)]
        )
      end

      it "returns the presentation_breakdowns" do
        expect(subject).to eq([
          {
            presentation_by: {"department" => "engineering"},
            units: "60.0"
          }
        ])
      end
    end

    context "when fee has a composite presentation_breakdown" do
      let(:charge) do
        create(:standard_charge, properties: {
          "amount" => "100",
          "presentation_group_keys" => [
            {"value" => "department", "options" => {"display_in_invoice" => true}},
            {"value" => "region", "options" => {"display_in_invoice" => true}}
          ]
        })
      end
      let(:fee) do
        build(
          :charge_fee,
          charge:,
          presentation_breakdowns: [
            build(
              :presentation_breakdown,
              :with_composite_presentation_by
            )
          ]
        )
      end

      it "returns the presentation_breakdowns" do
        expect(subject).to eq([
          {
            presentation_by: {"department" => "engineering", "region" => "eu"},
            units: "60.0"
          }
        ])
      end
    end
  end
end
