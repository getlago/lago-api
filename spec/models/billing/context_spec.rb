# frozen_string_literal: true

require "rails_helper"

RSpec.describe Billing::Context do
  describe ".from" do
    it "rejects missing records" do
      expect { described_class.from }
        .to raise_error(ArgumentError, "exactly one of subscription or contract is required")
    end

    it "rejects both records" do
      expect { described_class.from(subscription: build(:subscription), contract: build(:contract)) }
        .to raise_error(ArgumentError, "exactly one of subscription or contract is required")
    end

    it "rejects a timezone for a subscription" do
      expect { described_class.from(subscription: build(:subscription), timezone: "Asia/Tokyo") }
        .to raise_error(ArgumentError, "a timezone can only be given for a contract")
    end
  end

  describe ".for_contract_rate_card" do
    subject(:context) { described_class.for_contract_rate_card(card) }

    let(:customer) { build_stubbed(:customer, timezone: "America/New_York") }
    let(:contract) { build_stubbed(:contract, customer:, organization: customer.organization) }
    let(:card) { build_stubbed(:contract_rate_card, contract:, organization: contract.organization, billing_timezone:) }
    let(:billing_timezone) { "Europe/Paris" }

    it "builds a contract context on the card timezone" do
      expect(context.contract).to eq(contract)
      expect(context.timezone).to eq("Europe/Paris")
    end

    context "when the card has no stored timezone" do
      let(:billing_timezone) { nil }

      it "uses the customer's applicable timezone" do
        expect(context.timezone).to eq("America/New_York")
      end
    end
  end

  context "with a subscription" do
    subject(:context) { described_class.from(subscription:) }

    let(:subscription) { build_stubbed(:subscription) }

    it "exposes explicit identity and shared billing attributes" do
      expect(context.subscription).to eq(subscription)
      expect(context.contract).to be_nil
      expect(context.subscription_id).to eq(subscription.id)
      expect(context.contract_id).to be_nil
      expect(context.subscription?).to be(true)
      expect(context.contract?).to be(false)
      expect(context).not_to respond_to(:id)
      expect(context).not_to respond_to(:billing_entity)
      expect(context.organization_id).to eq(subscription.organization_id)
      expect(context.customer).to eq(subscription.customer)
      expect(context.external_id).to eq(subscription.external_id)
      expect(context.purchase_order_number).to eq(subscription.purchase_order_number)
      expect(context.applicable_billing_entity_id).to eq(subscription.applicable_billing_entity_id)
      expect(context.subscription_at).to eq(subscription.subscription_at)
      expect(context.organization).to eq(subscription.organization)
      expect(context.currency).to eq(subscription.plan.amount_currency)
      expect(context.fees.proxy_association.owner).to eq(subscription)
      expect(context.plan_id).to eq(subscription.plan_id)
      expect(context.anniversary?).to eq(subscription.anniversary?)
      expect(context.active?).to eq(subscription.active?)
      expect(context).not_to respond_to(:plan)
      expect(context.timezone).to eq(subscription.customer.applicable_timezone)
    end

    context "with connections" do
      let(:subscription) { create(:subscription) }
      let(:stripe) { create(:stripe_customer, customer: subscription.customer, organization: subscription.organization, is_default: true) }
      let(:gocardless) { create(:gocardless_customer, customer: subscription.customer, organization: subscription.organization) }
      let(:xero) { create(:xero_customer, customer: subscription.customer, organization: subscription.organization, is_default: true) }

      before do
        stripe
        xero
        create(:billing_object_connection, owner: subscription, organization: subscription.organization,
          category: :payment, behavior: :specific, payment_provider_customer: gocardless)
      end

      it "returns the subscription overrides over the customer default connections" do
        expect(context.connection_snapshot).to eq("payment" => gocardless, "accounting" => xero)
      end
    end

    context "when the subscription has a billing entity" do
      let(:billing_entity) { build_stubbed(:billing_entity) }
      let(:subscription) { build_stubbed(:subscription, billing_entity:) }

      it "uses the subscription billing entity" do
        expect(context.applicable_billing_entity).to eq(billing_entity)
      end
    end

    context "when the subscription has no billing entity" do
      let(:billing_entity) { build_stubbed(:billing_entity) }
      let(:customer) { build_stubbed(:customer, billing_entity:) }
      let(:subscription) { build_stubbed(:subscription, customer:, organization: customer.organization) }

      it "uses the customer billing entity" do
        expect(context.applicable_billing_entity).to eq(billing_entity)
      end
    end
  end

  describe "#tax_integration_customer" do
    let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
    let(:customer) { create(:customer, organization:) }
    let(:anrok_customer) { create(:anrok_customer, customer:) }

    before { anrok_customer }

    context "with a subscription" do
      subject(:context) { described_class.from(subscription:) }

      let(:subscription) { create(:subscription, customer:, organization:) }

      it "returns the customer's tax connection" do
        expect(context.tax_integration_customer).to eq(anrok_customer)
      end

      context "when the subscription skips the tax connection" do
        before { create(:billing_object_connection, owner: subscription, category: :tax, behavior: :skip) }

        it "returns nil" do
          expect(context.tax_integration_customer).to be_nil
        end

        context "without multi_connection" do
          let(:organization) { create(:organization) }

          it "returns the customer's tax connection" do
            expect(context.tax_integration_customer).to eq(anrok_customer)
          end

          context "with a previewed customer" do
            let(:customer) { build(:customer, organization:) }
            let(:subscription) { build(:subscription, customer:, organization:) }
            let(:anrok_customer) { build(:anrok_customer, customer:) }

            before { customer.integration_customers = [anrok_customer] }

            it "returns the tax link it holds in memory" do
              expect(context.tax_integration_customer).to eq(anrok_customer)
            end
          end
        end
      end
    end

    context "with a contract" do
      subject(:context) { described_class.from(contract:) }

      let(:contract) { create(:contract, customer:, organization: customer.organization) }

      it "returns the customer's tax connection" do
        expect(context.tax_integration_customer).to eq(anrok_customer)
      end
    end
  end

  describe "#last_billed_charges_to_datetime" do
    subject(:context) { described_class.from(subscription:) }

    let(:subscription) { create(:subscription) }
    let(:before) { Time.zone.parse("2026-06-01") }
    let(:may_end) { Time.zone.parse("2026-05-31").end_of_day.floor(6) }
    let(:april_end) { Time.zone.parse("2026-04-30").end_of_day.floor(6) }

    def invoice_period(charges_to_datetime, invoicing_reason: :subscription_periodic)
      create(:invoice_subscription, subscription:, invoicing_reason:,
        charges_from_datetime: charges_to_datetime.beginning_of_month, charges_to_datetime:)
    end

    before do
      invoice_period(april_end - 1.month)
      invoice_period(april_end)
      invoice_period(may_end, invoicing_reason: :progressive_billing)
      invoice_period(before.end_of_month.floor(6))
    end

    it "returns the end of the latest period billed before the time, progressive billing aside" do
      expect(context.last_billed_charges_to_datetime(before:)).to eq(april_end)
    end

    it "loads it once per time" do
      context.last_billed_charges_to_datetime(before:)
      invoice_period(may_end)

      expect(context.last_billed_charges_to_datetime(before:)).to eq(april_end)
      expect(context.last_billed_charges_to_datetime(before: before + 1.second)).to eq(may_end)
    end

    context "with a terminating invoice" do
      before { invoice_period(may_end, invoicing_reason: :subscription_terminating) }

      it "counts it as billed" do
        expect(context.last_billed_charges_to_datetime(before:)).to eq(may_end)
      end
    end

    context "with a contract" do
      subject(:context) { described_class.from(contract:) }

      let(:contract) { create(:contract) }
      let(:contract_rate_card) { create(:contract_rate_card, organization: contract.organization, contract:) }
      let(:other_card) { create(:contract_rate_card, organization: contract.organization, contract:) }

      def close_coverage(coverage_ended_at, card: contract_rate_card, action_type: "close_metered_arrears", **attributes)
        create(:billing_operation, organization: contract.organization, contract_rate_card: card, action_type:,
          reason: :periodic_continuation, billing_at: coverage_ended_at, target_cycle_started_at: coverage_ended_at - 1.month,
          coverage_ended_at:, processed_at: coverage_ended_at, **attributes)
      end

      before do
        close_coverage(Time.zone.parse("2026-04-01"))
        close_coverage(Time.zone.parse("2026-05-01"))
        close_coverage(Time.zone.parse("2026-06-01"), processed_at: nil)
        close_coverage(Time.zone.parse("2026-06-01"), processed_at: nil, cancelled_at: Time.zone.parse("2026-05-20"),
          cancellation_reason: :rate_change)
        close_coverage(Time.zone.parse("2026-06-01"), action_type: "renew_recurring_metered_advance")
        close_coverage(Time.zone.parse("2026-06-01"), card: other_card)
        close_coverage(Time.zone.parse("2026-07-01"))
      end

      it "returns the inclusive end of the card's latest processed arrears close ending by the time" do
        expect(context.last_billed_charges_to_datetime(before:, contract_rate_card:)).to eq(april_end)
      end

      it "counts a close ending at the time" do
        expect(context.last_billed_charges_to_datetime(before: before + 1.month, contract_rate_card:))
          .to eq(BillingSegment.inclusive_end(before + 1.month))
      end

      it "loads it once per time and card" do
        context.last_billed_charges_to_datetime(before:, contract_rate_card:)
        close_coverage(before)

        expect(context.last_billed_charges_to_datetime(before:, contract_rate_card:)).to eq(april_end)
        expect(context.last_billed_charges_to_datetime(before:, contract_rate_card: other_card))
          .to eq(BillingSegment.inclusive_end(before))
      end

      it "returns nil without a card" do
        expect(context.last_billed_charges_to_datetime(before:)).to be_nil
      end
    end
  end

  context "with a contract" do
    subject(:context) { described_class.from(contract:) }

    let(:contract) { build_stubbed(:contract) }

    it "exposes contract identity and shared billing attributes" do
      expect(context.contract).to eq(contract)
      expect(context.subscription).to be_nil
      expect(context.contract_id).to eq(contract.id)
      expect(context.contract?).to be(true)
      expect(context.subscription?).to be(false)
      expect(context).not_to respond_to(:id)
      expect(context).not_to respond_to(:billing_entity)
      expect(context.organization_id).to eq(contract.organization_id)
      expect(context.customer).to eq(contract.customer)
      expect(context.external_id).to eq(contract.external_id)
      expect(context.applicable_billing_entity).to eq(contract.applicable_billing_entity)
      expect(context.purchase_order_number).to eq(contract.purchase_order_number)
      expect(context.applicable_billing_entity_id).to eq(contract.applicable_billing_entity_id)
      expect(context.active?).to eq(contract.active?)
      expect(context.subscription_at).to eq(contract.started_at)
      expect(context.started_at).to eq(contract.started_at)
      expect(context.organization).to eq(contract.organization)
      expect(context.currency).to eq(contract.currency)
      expect(context.fees.proxy_association.owner).to eq(contract)
      expect(context.plan_id).to be_nil
    end

    it "prevents using contract identity in subscription queries" do
      expect { context.subscription_id }
        .to raise_error(NotImplementedError, "contract-backed billing contexts do not have a subscription id")
    end

    context "with a customer timezone" do
      let(:customer) { build_stubbed(:customer, timezone: "America/New_York") }
      let(:contract) { build_stubbed(:contract, customer:, organization: customer.organization) }

      it "uses the customer timezone" do
        expect(context.timezone).to eq("America/New_York")
      end

      it "uses the customer timezone for date differences" do
        expect(
          context.date_diff_with_timezone(
            Time.zone.parse("2026-03-01 05:00:00"),
            Time.zone.parse("2026-03-31 03:59:59")
          )
        ).to eq(30)
      end

      context "with a timezone override" do
        subject(:context) { described_class.from(contract:, timezone: "Asia/Tokyo") }

        # 2026-03-01 05:00Z to 2026-03-31 04:00Z is exactly 30 * 24 hours.
        let(:from_datetime) { Time.zone.parse("2026-03-01 05:00:00") }
        let(:to_datetime) { Time.zone.parse("2026-03-31 04:00:00") }

        it "uses the given timezone" do
          expect(context.timezone).to eq("Asia/Tokyo")
        end

        it "uses the given timezone for date differences" do
          # Tokyo keeps UTC+9 all month: 30 days.
          expect(context.date_diff_with_timezone(from_datetime, to_datetime)).to eq(30)
          # New York moves from UTC-5 to UTC-4 on 8 March, which adds an hour: 30 days and 1 hour, rounded up to 31.
          expect(described_class.from(contract:).date_diff_with_timezone(from_datetime, to_datetime)).to eq(31)
        end
      end
    end

    context "when terminated" do
      let(:terminated_at) { Time.zone.parse("2026-03-15 12:00:00") }
      let(:contract) { build_stubbed(:contract, status: :terminated, terminated_at:) }

      it "delegates termination checks" do
        expect(context.terminated_at?(terminated_at + 1.second)).to be(true)
      end
    end

    context "with connections" do
      let(:contract) { create(:contract) }
      let(:stripe) { create(:stripe_customer, customer: contract.customer, organization: contract.organization, is_default: true) }
      let(:gocardless) { create(:gocardless_customer, customer: contract.customer, organization: contract.organization) }
      let(:xero) { create(:xero_customer, customer: contract.customer, organization: contract.organization, is_default: true) }

      before do
        stripe
        xero
        create(:billing_object_connection, owner: contract, organization: contract.organization,
          category: :payment, behavior: :specific, payment_provider_customer: gocardless)
      end

      it "returns the contract overrides over the customer default connections" do
        expect(context.connection_snapshot).to eq("payment" => gocardless, "accounting" => xero)
      end
    end

    it "allows recurring aggregation to recover opening balances from contract events" do
      expect(context.previous_subscription_id?).to be(true)
    end

    it "rejects subscription-only lifecycle methods" do
      %i[
        invoice_subscriptions
        previous_subscription
        previous_subscription_id
        next_subscription
        upgraded?
        downgraded?
      ].each do |method_name|
        expect { context.public_send(method_name) }
          .to raise_error(NotImplementedError, "contract-backed billing contexts do not have #{method_name} yet")
      end
    end
  end
end
