# frozen_string_literal: true

require "rails_helper"

RSpec.describe Contract do
  subject(:contract) { build(:contract) }

  it_behaves_like "paper_trail traceable"
  it_behaves_like "a model with a purchase order number"

  it_behaves_like "a connection-resolvable billing object" do
    let(:resolvable) { create(:contract) }
  end

  describe "enums" do
    it do
      expect(subject).to define_enum_for(:status)
        .backed_by_column_of_type(:enum)
        .validating
        .with_values(draft: "draft", pending: "pending", active: "active", terminated: "terminated", canceled: "canceled")
      expect(subject).to define_enum_for(:payment_method_type)
        .backed_by_column_of_type(:enum)
        .validating
        .with_prefix
        .with_values(provider: "provider", manual: "manual")
    end
  end

  describe "BILLABLE_STATUSES" do
    it "holds only the active status" do
      expect(described_class::BILLABLE_STATUSES).to eq(%w[active])
    end
  end

  describe "ignored columns" do
    it "ignores the dropped billing_time column" do
      expect(described_class.ignored_columns).to include("billing_time")
      expect(described_class.column_names).not_to include("billing_time")
    end
  end

  describe "associations" do
    it do
      expect(contract).to belong_to(:organization)
      expect(contract).to belong_to(:customer)
      expect(contract).to belong_to(:catalog_plan).optional
      expect(contract).to belong_to(:billing_entity).optional
      expect(contract).to belong_to(:payment_method).optional
      expect(contract).to have_many(:applied_rate_cards).class_name("ContractRateCard")
      expect(contract).to have_many(:billing_object_connections).dependent(:destroy)
      expect(contract).to have_many(:wallets).class_name("CatalogWallet")
      expect(contract).to have_many(:daily_usages)
      expect(contract).to have_many(:fees)
      expect(contract).to have_many(:entitlements).class_name("Entitlement::Entitlement")
      expect(contract).to have_many(:entitlement_removals).class_name("Entitlement::SubscriptionFeatureRemoval")
      expect(contract).to have_many(:invoices).through(:fees)
      expect(contract).to have_many(:applied_invoice_custom_sections).class_name("Contract::AppliedInvoiceCustomSection").dependent(:destroy)
      expect(contract).to have_many(:selected_invoice_custom_sections).through(:applied_invoice_custom_sections).source(:invoice_custom_section)
      expect(contract).to have_many(:applied_taxes).class_name("Contract::AppliedTax").dependent(:destroy)
      expect(contract).to have_many(:taxes).through(:applied_taxes)
      expect(contract).to have_many(:contract_alerts).class_name("UsageMonitoring::ContractAlert")
        .with_foreign_key(:contract_external_id).with_primary_key(:external_id)
      expect(contract).to have_one(:contract_activity).class_name("UsageMonitoring::ContractActivity")
    end

    it "lists the kept alerts of its external id in its organization only" do
      contract = create(:contract)
      organization = contract.organization
      alert = create(:contract_alert, organization:, contract_external_id: contract.external_id)
      create(:contract_alert, organization:, contract_external_id: contract.external_id, code: "discarded", deleted_at: Time.current)
      create(:contract_alert, organization:)
      create(:contract_alert, organization: create(:organization), contract_external_id: contract.external_id)

      expect(contract.contract_alerts).to eq([alert])
    end

    it "resolves a discarded customer and catalog plan" do
      customer = create(:customer)
      catalog_plan = create(:catalog_plan, organization: customer.organization)
      contract = create(:contract, customer:, catalog_plan:, organization: customer.organization)

      customer.discard!
      catalog_plan.discard!

      expect(contract.reload.customer).to eq(customer)
      expect(contract.catalog_plan).to eq(catalog_plan)
    end
  end

  describe "validations" do
    it do
      expect(subject).to validate_presence_of(:external_id)
      expect(subject).to validate_presence_of(:code).on(:create)
    end

    describe "currency validation" do
      it "accepts a known currency and refuses another one" do
        expect(build(:contract, currency: "USD")).to be_valid

        contract = build(:contract, currency: "XXX")
        expect(contract).not_to be_valid
        expect(contract.errors.messages[:currency]).to eq(["value_is_invalid"])
      end

      it "accepts a contract stored without a currency" do
        contract = create(:contract, currency: nil)

        expect(contract.update(name: "Renamed")).to be(true)
        expect(contract.reload.read_attribute(:currency)).to be_nil
      end
    end

    describe "code validation" do
      let(:organization) { create(:organization) }
      let(:customer) { create(:customer, organization:) }
      let(:existing) { create(:contract, :terminated, organization:, customer:, external_id: "contract-1", code: "initial") }

      before { existing }

      it "rejects reusing a code for the same external id, including historical contracts" do
        contract = build(:contract, organization:, customer:, external_id: existing.external_id, code: existing.code)

        expect(contract).not_to be_valid
        expect(contract.errors.of_kind?(:code, :taken)).to be(true)
      end

      it "allows the same code for another external id of the same customer" do
        contract = build(:contract, organization:, customer:, external_id: "contract-2", code: existing.code)

        expect(contract).to be_valid
      end

      it "allows the same external id and code in another organization" do
        contract = build(:contract, external_id: existing.external_id, code: existing.code)

        expect(contract).to be_valid
      end

      it "does not allow changing the code" do
        expect(existing.update(code: "changed")).to be(false)
        expect(existing.errors.of_kind?(:code, :value_is_not_editable)).to be(true)
        expect(existing.errors.messages[:code]).to eq(["value_is_not_editable"])
        expect(existing.reload.code).to eq("initial")
      end

      context "when an older API instance created the contract without a code" do
        before { described_class.where(id: existing.id).update_all(code: nil, updated_at: Time.current) } # rubocop:disable Rails/SkipsModelValidations

        it "still allows updating its other fields during rollout" do
          expect(existing.reload.update(name: "Renamed")).to be(true)
          expect(existing.reload).to have_attributes(name: "Renamed", code: nil)
        end
      end

      it "enforces uniqueness in the database when model validation is skipped" do
        duplicate = build(:contract, :canceled, organization:, customer:, external_id: existing.external_id, code: existing.code)

        expect { duplicate.save!(validate: false) }.to raise_error(ActiveRecord::RecordNotUnique)
      end
    end

    describe "payment_method_type validation" do
      it "rejects an unsupported payment method type" do
        contract.payment_method_type = "unsupported"

        expect(contract).not_to be_valid
        expect(contract.errors.of_kind?(:payment_method_type, :inclusion)).to be(true)
      end
    end

    it "rejects an ended_at before started_at" do
      contract = build(:contract, started_at: Time.zone.parse("2026-02-15"), ended_at: Time.zone.parse("2026-02-01"))

      expect(contract).not_to be_valid
      expect(contract.errors.where(:ended_at, :must_be_after_started_at)).to be_present
    end

    describe "live external id uniqueness (database)" do
      it "allows one pending and one active but never two of either" do
        organization = create(:organization)
        customer = create(:customer, organization:)
        create(:contract, organization:, customer:, external_id: "c-1")
        create(:contract, :pending, organization:, customer:, external_id: "c-1")

        expect { create(:contract, organization:, customer:, external_id: "c-1") }
          .to raise_error(ActiveRecord::RecordNotUnique)
      end

      it "never allows two drafts" do
        organization = create(:organization)
        customer = create(:customer, organization:)
        create(:contract, :draft, organization:, customer:, external_id: "c-1")

        expect { create(:contract, :draft, organization:, customer:, external_id: "c-1") }
          .to raise_error(ActiveRecord::RecordNotUnique, /index_contracts_on_live_external_id/)
      end

      it "does not constrain finished contracts" do
        organization = create(:organization)
        customer = create(:customer, organization:)
        create(:contract, :terminated, organization:, customer:, external_id: "c-1")
        create(:contract, :terminated, organization:, customer:, external_id: "c-1")

        expect { create(:contract, organization:, customer:, external_id: "c-1") }.not_to raise_error
      end
    end
  end

  describe "#billing_entity" do
    it "persists an optional billing entity" do
      billing_entity = create(:billing_entity, organization: contract.organization)
      contract.update!(billing_entity:)

      expect(contract.reload.billing_entity).to eq(billing_entity)
      expect(contract.billing_entity_id).to eq(billing_entity.id)
    end

    it "returns nil when no override is set, including when preloaded" do
      contract.save!

      expect(contract.reload.billing_entity).to be_nil
      expect(contract.billing_entity_id).to be_nil
      expect(described_class.includes(:billing_entity).find(contract.id).billing_entity).to be_nil
    end
  end

  describe "#applicable_billing_entity" do
    it "prefers the explicit billing entity" do
      billing_entity = create(:billing_entity, organization: contract.organization)
      contract.update!(billing_entity:)

      expect(contract.reload.applicable_billing_entity).to eq(billing_entity)
      expect(contract.applicable_billing_entity_id).to eq(billing_entity.id)
    end

    it "falls back to the customer billing entity when no override is set" do
      expect(contract.applicable_billing_entity).to eq(contract.customer.billing_entity)
      expect(contract.applicable_billing_entity_id).to eq(contract.customer.billing_entity_id)
    end

    it "returns nil without a billing entity or customer" do
      contract.customer = nil

      expect(contract.applicable_billing_entity).to be_nil
      expect(contract.applicable_billing_entity_id).to be_nil
    end
  end

  describe "#consolidate_invoice" do
    it "defaults to consolidated invoices" do
      contract.save!

      expect(contract.reload.consolidate_invoice).to be(true)
    end

    it "persists opting out of invoice consolidation" do
      contract.update!(consolidate_invoice: false)

      expect(contract.reload.consolidate_invoice).to be(false)
    end
  end

  describe "#purchase_order_number" do
    it "persists the normalized purchase order number" do
      contract.update!(purchase_order_number: "  PO-123  ")

      expect(contract.reload.purchase_order_number).to eq("PO-123")
    end
  end

  describe "#payment_method" do
    it "persists an optional payment method" do
      payment_method = create(:payment_method, organization: contract.organization, customer: contract.customer)
      contract.update!(payment_method:)

      expect(contract.reload.payment_method).to eq(payment_method)
    end
  end

  describe "#payment_method_type" do
    it "defaults to provider payments" do
      contract.save!

      expect(contract.reload).to be_payment_method_type_provider
    end

    it "persists manual payments" do
      contract.update!(payment_method_type: :manual)

      expect(contract.reload).to be_payment_method_type_manual
    end
  end

  describe "#invoices" do
    it "returns each invoice once across multiple contract fees" do
      contract.save!
      invoice = create(:invoice, organization: contract.organization, customer: contract.customer)
      contract_rate_card = create(:contract_rate_card, organization: contract.organization, contract:)
      rate = create(:rate_card_rate, organization: contract.organization, rate_card: contract_rate_card.rate_card)
      2.times do
        create(:product_fee, invoice:, contract:, contract_rate_card:, rate_card_rate: rate, organization: contract.organization)
      end

      expect(contract.invoices).to eq([invoice])
    end
  end

  describe "#effective_billing_anchor_date" do
    it "prefers the explicit anchor" do
      contract = build(:contract, billing_anchor_date: Date.new(2026, 1, 1), started_at: Time.zone.parse("2026-02-15"))

      expect(contract.effective_billing_anchor_date).to eq(Date.new(2026, 1, 1))
      expect(contract.effective_billing_anchor_date(timezone: "America/Los_Angeles")).to eq(Date.new(2026, 1, 1))
    end

    it "falls back to the day the contract starts" do
      contract = build(:contract, billing_anchor_date: nil, started_at: Time.zone.parse("2026-02-15"))
      expect(contract.effective_billing_anchor_date).to eq(Date.new(2026, 2, 15))

      upcoming = build(:contract, :pending, billing_anchor_date: nil, started_at: Time.zone.parse("2026-03-01"))
      expect(upcoming.effective_billing_anchor_date).to eq(Date.new(2026, 3, 1))
    end

    it "derives the fallback in the customer's timezone" do
      customer = create(:customer, timezone: "America/Los_Angeles")
      contract = build(
        :contract,
        customer:,
        organization: customer.organization,
        billing_anchor_date: nil,
        started_at: Time.zone.parse("2026-10-01T02:00:00Z")
      )

      expect(contract.effective_billing_anchor_date).to eq(Date.new(2026, 9, 30))
    end

    context "without a start or a signed anchor" do
      let(:contract) { build(:contract, billing_anchor_date: nil, started_at: nil) }

      it "has no fallback" do
        expect(contract.effective_billing_anchor_date).to be_nil
      end
    end
  end

  describe "#billing_ends_at" do
    subject(:contract) { build(:contract, ended_at:, terminated_at:) }

    let(:ended_at) { nil }
    let(:terminated_at) { nil }

    it "is nil while the contract is open-ended" do
      expect(contract.billing_ends_at).to be_nil
    end

    context "with a planned end" do
      let(:ended_at) { Time.utc(2026, 6, 1) }

      it "is the planned end" do
        expect(contract.billing_ends_at).to eq(ended_at)
      end

      context "when terminated earlier" do
        let(:terminated_at) { Time.utc(2026, 3, 15) }

        it "is the termination" do
          expect(contract.billing_ends_at).to eq(terminated_at)
        end
      end

      context "when terminated later" do
        let(:terminated_at) { Time.utc(2026, 7, 1) }

        it "stays the planned end" do
          expect(contract.billing_ends_at).to eq(ended_at)
        end
      end
    end
  end

  describe "#billing_cycle_credit_allocations" do
    subject(:contract) { create(:contract, organization:, customer:) }

    let(:organization) { create(:organization) }
    let(:customer) { create(:customer, organization:) }
    let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, contract:) }
    let(:discarded_wallet) { create(:catalog_wallet, organization:, customer:, contract:, deleted_at: Time.current) }
    let(:other_contract_wallet) { create(:catalog_wallet, organization:, customer:) }
    let(:kept_credit_allocation) { create(:catalog_wallet_credit_allocation, organization:, catalog_wallet:) }

    before do
      kept_credit_allocation
      create(:catalog_wallet_credit_allocation, :ongoing_balance, organization:, catalog_wallet:)
      create(:catalog_wallet_credit_allocation, organization:, catalog_wallet:, deleted_at: Time.current)
      create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: discarded_wallet)
      create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: other_contract_wallet)
      create(:catalog_wallet_credit_allocation, organization: create(:organization), catalog_wallet:)
    end

    it "returns the kept billing_cycle credit allocations of the contract's kept wallets" do
      expect(contract.billing_cycle_credit_allocations).to contain_exactly(kept_credit_allocation)
    end
  end

  describe "#open_for_wallet_credit?" do
    subject(:contract) { build(:contract, status:, ended_at:, terminated_at:) }

    let(:status) { :active }
    let(:ended_at) { nil }
    let(:terminated_at) { nil }

    around { |example| freeze_time { example.run } }

    it "is true while the contract is active and open-ended" do
      expect(contract.open_for_wallet_credit?).to be(true)
    end

    context "with a pending contract" do
      let(:status) { :pending }

      it "is false" do
        expect(contract.open_for_wallet_credit?).to be(false)
      end
    end

    context "with a planned end a second ahead" do
      let(:ended_at) { 1.second.from_now }

      it "is true" do
        expect(contract.open_for_wallet_credit?).to be(true)
      end
    end

    context "with a planned end now" do
      let(:ended_at) { Time.current }

      it "is false" do
        expect(contract.open_for_wallet_credit?).to be(false)
      end
    end

    context "with a termination a minute ago and no planned end" do
      let(:terminated_at) { 1.minute.ago }

      it "is false" do
        expect(contract.open_for_wallet_credit?).to be(false)
      end
    end
  end

  describe "#editable?" do
    it "is true only while the contract is draft or pending" do
      expect(build(:contract, :draft).editable?).to be(true)
      expect(build(:contract, :pending).editable?).to be(true)
      expect(build(:contract, status: :active).editable?).to be(false)
      expect(build(:contract, :terminated).editable?).to be(false)
      expect(build(:contract, :canceled).editable?).to be(false)
    end
  end

  describe "#activation_due?" do
    subject(:activation_due) { contract.activation_due?(at: timestamp) }

    let(:contract) { build(:contract, status:, started_at:, customer:) }
    let(:status) { :pending }
    let(:started_at) { Time.utc(2026, 9, 30) }
    let(:timestamp) { started_at }
    let(:customer) { build(:customer) }

    it "is true at the start instant" do
      expect(activation_due).to be(true)
    end

    context "when the start is in the future" do
      let(:timestamp) { started_at - 1.second }

      it "is false" do
        expect(activation_due).to be(false)
      end
    end

    context "when the start has passed" do
      let(:timestamp) { started_at + 1.second }

      it "is true" do
        expect(activation_due).to be(true)
      end
    end

    context "without a start" do
      let(:started_at) { nil }
      let(:timestamp) { Time.utc(2026, 9, 30) }

      it "is false" do
        expect(activation_due).to be(false)
      end
    end

    %i[draft active terminated canceled].each do |contract_status|
      context "when the contract is #{contract_status}" do
        let(:status) { contract_status }

        it "is false" do
          expect(activation_due).to be(false)
        end
      end
    end

    context "when the customer is discarded" do
      let(:customer) { build(:customer, deleted_at: timestamp) }

      it "is false" do
        expect(activation_due).to be(false)
      end
    end
  end

  describe "#awaiting_first_rate_card?" do
    subject(:contract) { create(:contract, :pending, catalog_plan:) }

    let(:catalog_plan) { nil }

    it "is true without a plan nor a rate card" do
      expect(contract.awaiting_first_rate_card?).to be(true)
    end

    it "is false with a rate card, and true again once it is removed" do
      card = create(:contract_rate_card, contract:)
      expect(contract.awaiting_first_rate_card?).to be(false)

      card.discard!
      expect(contract.awaiting_first_rate_card?).to be(true)
    end

    context "with a plan" do
      let(:catalog_plan) { create(:catalog_plan) }

      it "is false, even without a rate card" do
        expect(contract.awaiting_first_rate_card?).to be(false)
      end
    end
  end

  describe "#billing_finished?" do
    subject(:contract) { create(:contract, :terminated) }

    let(:contract_rate_card) { create(:contract_rate_card, organization: contract.organization, contract:) }

    def create_operation(**attributes)
      create(:billing_operation, organization: contract.organization, customer: contract.customer, contract_rate_card:, **attributes)
    end

    it "is true once every operation is processed and its invoice finalized" do
      create_operation(processed_at: Time.current, invoice: create(:invoice, customer: contract.customer, status: :finalized))
      create_operation(processed_at: Time.current)
      create_operation(cancelled_at: Time.current, cancellation_reason: :contract_termination)

      expect(contract.billing_finished?).to be(true)
    end

    it "is false while an operation is pending" do
      create_operation

      expect(contract.billing_finished?).to be(false)
    end

    it "ignores the pending operations of another contract of the customer" do
      other_contract = create(:contract, organization: contract.organization, customer: contract.customer)
      create(:billing_operation, organization: contract.organization, customer: contract.customer,
        contract_rate_card: create(:contract_rate_card, organization: contract.organization, contract: other_contract))

      expect(contract.billing_finished?).to be(true)
    end

    it "ignores a pending operation that is never processed" do
      create_operation(action_type: "reconcile_advance_coverage", reason: :rate_change)

      expect(contract.billing_finished?).to be(true)
    end

    it "waits for pending termination adjustments" do
      create_operation(action_type: "reconcile_advance_coverage", reason: :contract_termination)

      expect(contract.billing_finished?).to be(false)
    end

    it "is false while a draft or generating invoice can still be computed again" do
      draft_operation = create_operation(processed_at: Time.current, invoice: create(:invoice, :draft, customer: contract.customer))
      expect(contract.billing_finished?).to be(false)

      draft_operation.invoice.update!(status: :generating)
      expect(contract.billing_finished?).to be(false)
    end

    context "when a priced card still has an obligation on its clock" do
      before { create(:rate_card_rate, organization: contract.organization, rate_card: contract_rate_card.rate_card) }

      it "is false until the obligation is billed" do
        contract_rate_card.update!(next_billing_at: Time.current)
        expect(contract.billing_finished?).to be(false)

        contract_rate_card.update!(next_billing_at: nil)
        expect(contract.billing_finished?).to be(true)
      end
    end

    it "ignores the clock of a card with no price" do
      contract_rate_card.update!(next_billing_at: Time.current)

      expect(contract.billing_finished?).to be(true)
    end

    context "when the contract is active" do
      subject(:contract) { create(:contract) }

      it { expect(contract.billing_finished?).to be(false) }
    end
  end

  describe "#sync_from_plan?" do
    let(:catalog_plan) { build_stubbed(:catalog_plan) }

    # Null is a contract created by a version older than the column.
    [true, nil].each do |sync_from_plan|
      it "is true for a contract with a plan and #{sync_from_plan.inspect}, which reads its plan" do
        contract = build_stubbed(:contract, catalog_plan:, sync_from_plan:)

        expect(contract).to have_attributes(sync_from_plan?: true, synced_plan: catalog_plan, synced_plan_id: catalog_plan.id)
      end
    end

    it "is false for a contract that doesn't follow its plan" do
      contract = build_stubbed(:contract, catalog_plan:, sync_from_plan: false)

      expect(contract).to have_attributes(sync_from_plan?: false, synced_plan: nil, synced_plan_id: nil)
    end

    [true, false, nil].each do |sync_from_plan|
      it "is false for a plan-less contract with #{sync_from_plan.inspect}" do
        contract = build_stubbed(:contract, catalog_plan: nil, sync_from_plan:)

        expect(contract).to have_attributes(sync_from_plan?: false, synced_plan: nil, synced_plan_id: nil)
      end
    end
  end

  describe "sync scopes" do
    let(:organization) { create(:organization) }
    let(:customer) { create(:customer, organization:) }
    let(:catalog_plan) { create(:catalog_plan, organization:) }
    let(:synced) { [true, nil].map { create(:contract, organization:, customer:, catalog_plan:, sync_from_plan: it) } }
    let(:not_synced) { create(:contract, organization:, customer:, catalog_plan:, sync_from_plan: false) }
    let(:plan_less) { [false, nil].map { create(:contract, organization:, customer:, sync_from_plan: it) } }

    before { [synced, not_synced, plan_less] }

    describe ".synced_from_plan" do
      it { expect(described_class.synced_from_plan).to match_array(synced) }
    end

    describe ".not_synced_from_plan" do
      it { expect(described_class.not_synced_from_plan).to match_array([not_synced, *plan_less]) }
    end
  end

  describe "#alerts_awaiting_billing" do
    subject(:contract) { create(:contract, organization:, customer:, started_at: Time.utc(2026, 11, 1)) }

    let(:organization) { create(:organization) }
    let(:customer) { create(:customer, organization:, timezone: "UTC") }
    let(:timestamp) { Time.utc(2026, 12, 1, 0, 5) }
    let(:priced_rate_card) { create(:rate_card_rate, organization:).rate_card }
    let(:rate_card) { priced_rate_card }
    # A monthly card billed in arrears: its clock is due at the end of November
    let(:next_billing_at) { Time.utc(2026, 12, 1) }
    let(:contract_rate_card) do
      create(:contract_rate_card, organization:, contract:, rate_card:, effective_date: Date.new(2026, 11, 1), next_billing_at:)
    end
    let(:interval_alert) { build(:contract_usage_amount_alert, organization:, contract_external_id: contract.external_id) }
    let(:lifetime_alert) { build(:contract_usage_amount_alert, :lifetime, organization:, contract_external_id: contract.external_id) }
    let(:alerts) { [interval_alert, lifetime_alert] }

    before { contract_rate_card }

    it "returns the lifetime alert while a closed period waits for the billing run" do
      expect(contract.alerts_awaiting_billing(alerts, timestamp)).to eq([lifetime_alert])
    end

    context "with lifetime alerts on products" do
      let(:product_alert) { lifetime_units_alert(priced_rate_card.product) }
      let(:alerts) { [product_alert, lifetime_units_alert(create(:product, :metered, organization:))] }

      def lifetime_units_alert(product)
        build(:contract_usage_units_alert, :lifetime, organization:, contract_external_id: contract.external_id, product:)
      end

      it "returns only the alert that reads the due card" do
        expect(contract.alerts_awaiting_billing(alerts, timestamp)).to eq([product_alert])
      end
    end

    context "when only a fixed card is due" do
      let(:rate_card) { create(:rate_card, :with_rate, organization:, product: create(:product, :fixed, organization:)) }

      it { expect(contract.alerts_awaiting_billing(alerts, timestamp)).to be_empty }
    end

    context "without a lifetime alert" do
      let(:alerts) { [interval_alert] }

      it { expect(contract.alerts_awaiting_billing(alerts, timestamp)).to be_empty }
    end

    context "when the billing run moved the clock" do
      let(:next_billing_at) { Time.utc(2027, 1, 1) }

      it { expect(contract.alerts_awaiting_billing(alerts, timestamp)).to be_empty }
    end

    context "when the card keeps no clock" do
      before { contract_rate_card.update!(next_billing_at: nil) }

      it { expect(contract.alerts_awaiting_billing(alerts, timestamp)).to be_empty }
    end

    context "when the card has no price, so billing never moves its clock" do
      let(:rate_card) { create(:rate_card, organization:) }

      it { expect(contract.alerts_awaiting_billing(alerts, timestamp)).to be_empty }
    end

    context "with a contract it replaced, still billing its last period" do
      let(:next_billing_at) { Time.utc(2027, 1, 1) }

      before do
        replaced = create(:contract, :terminated, organization:, customer:, external_id: contract.external_id,
          started_at: Time.utc(2026, 10, 1), terminated_at: Time.utc(2026, 12, 1))
        create(:contract_rate_card, organization:, contract: replaced, rate_card: priced_rate_card,
          effective_date: Date.new(2026, 10, 1), next_billing_at: Time.utc(2026, 12, 1))
      end

      it { expect(contract.alerts_awaiting_billing(alerts, timestamp)).to eq([lifetime_alert]) }
    end

    context "with the due clock of another external id, another customer or another organization" do
      let(:next_billing_at) { Time.utc(2027, 1, 1) }

      before do
        other_contract = create(:contract, organization:, customer:, started_at: Time.utc(2026, 11, 1))
        create(:contract_rate_card, organization:, contract: other_contract, rate_card: priced_rate_card,
          effective_date: Date.new(2026, 11, 1), next_billing_at: Time.utc(2026, 12, 1))

        reused_external_id = create(:contract, :terminated, organization:, customer: create(:customer, organization:, timezone: "UTC"),
          external_id: contract.external_id, started_at: Time.utc(2026, 10, 1), terminated_at: Time.utc(2026, 12, 1))
        create(:contract_rate_card, organization:, contract: reused_external_id, rate_card: priced_rate_card,
          effective_date: Date.new(2026, 10, 1), next_billing_at: Time.utc(2026, 12, 1))

        other_organization = create(:organization)
        other_customer = create(:customer, organization: other_organization, timezone: "UTC")
        same_external_id = create(:contract, organization: other_organization, customer: other_customer,
          external_id: contract.external_id, started_at: Time.utc(2026, 11, 1))
        create(:contract_rate_card, organization: other_organization, contract: same_external_id,
          rate_card: create(:rate_card_rate, organization: other_organization).rate_card,
          effective_date: Date.new(2026, 11, 1), next_billing_at: Time.utc(2026, 12, 1))
      end

      it { expect(contract.alerts_awaiting_billing(alerts, timestamp)).to be_empty }
    end
  end

  describe "#currency" do
    let(:organization) { create(:organization) }
    let(:customer) { create(:customer, organization:, currency: "USD") }
    let(:catalog_plan) { create(:catalog_plan, organization:, currency: "EUR") }

    it "reads the stored currency before the plan's and the customer's" do
      expect(build(:contract, organization:, customer:, catalog_plan:, currency: "GBP").currency).to eq("GBP")
    end

    it "keeps the stored currency when the customer's changes" do
      contract = create(:contract, organization:, customer:, currency: "USD")

      customer.update!(currency: "EUR")

      expect(described_class.find(contract.id).currency).to eq("USD")
    end

    context "without a stored currency" do
      it "prefers the plan currency over the customer currency" do
        expect(build(:contract, organization:, customer:, catalog_plan:, currency: nil).currency).to eq("EUR")
      end

      it "uses the customer currency for a plan-less contract" do
        expect(build(:contract, organization:, customer:, currency: nil).currency).to eq("USD")
      end

      it "falls back to the organization default when the customer has none" do
        no_currency = create(:customer, organization:, currency: nil)
        contract = build(:contract, organization:, customer: no_currency, currency: nil)

        expect(contract.currency).to eq(organization.default_currency)
      end
    end
  end

  describe "#invoice_name" do
    subject(:invoice_name) { contract.invoice_name }

    let(:contract) { build(:contract, name:, catalog_plan:, code: "acme-annual") }
    let(:name) { nil }
    let(:catalog_plan) { nil }

    context "with a name" do
      let(:name) { "Platform" }
      let(:catalog_plan) { build(:catalog_plan, name: "Growth", invoice_display_name: "Growth plan") }

      it { is_expected.to eq("Platform") }
    end

    context "with a plan and no name" do
      let(:catalog_plan) { build(:catalog_plan, name: "Growth", invoice_display_name: "Growth plan") }

      it { is_expected.to eq("Growth plan") }

      context "when the plan has no invoice display name" do
        let(:catalog_plan) { build(:catalog_plan, name: "Growth", invoice_display_name: nil) }

        it { is_expected.to eq("Growth") }
      end
    end

    context "without a plan" do
      context "with a name" do
        let(:name) { "Platform" }

        it { is_expected.to eq("Platform") }
      end

      context "without a name" do
        let(:name) { "" }

        it { is_expected.to eq("acme-annual") }
      end
    end
  end

  describe "#default_rate_card_lifecycle" do
    it "seeds the window and anchor from the contract" do
      customer = create(:customer, timezone: "America/Los_Angeles")
      contract = build(:contract, customer:, organization: customer.organization, started_at: Time.zone.parse("2026-10-01T02:00:00Z"))

      lifecycle = contract.default_rate_card_lifecycle

      expect(lifecycle[:effective_date]).to eq(Date.new(2026, 9, 30))
      expect(lifecycle[:billing_anchor_date]).to eq(contract.effective_billing_anchor_date)
      expect(lifecycle[:next_billing_at]).to eq(contract.started_at)
    end

    it "prefers a card anchor over the contract's signed anchor" do
      contract = build(:contract, started_at: Time.zone.parse("2026-02-15"), billing_anchor_date: Date.new(2026, 2, 1))

      expect(contract.default_rate_card_lifecycle(billing_anchor_date: Date.new(2026, 3, 1))[:billing_anchor_date]).to eq(Date.new(2026, 3, 1))
    end

    context "with a timezone" do
      let(:customer) { create(:customer, timezone: "America/New_York") }
      let(:contract) { build(:contract, customer:, organization: customer.organization, started_at: Time.zone.parse("2026-03-01T00:00:00Z")) }

      it "derives the start day and inherited anchor in that timezone" do
        lifecycle = contract.default_rate_card_lifecycle(timezone: "UTC")

        expect(lifecycle).to eq(
          effective_date: Date.new(2026, 3, 1),
          billing_anchor_date: Date.new(2026, 3, 1),
          next_billing_at: contract.started_at
        )
        # The contract-level anchor stays customer-local (2026-02-28 19:00 in New York)
        expect(contract.effective_billing_anchor_date).to eq(Date.new(2026, 2, 28))
      end

      it "keeps the contract's signed anchor" do
        contract.billing_anchor_date = Date.new(2026, 3, 10)

        expect(contract.default_rate_card_lifecycle(timezone: "UTC")[:billing_anchor_date]).to eq(Date.new(2026, 3, 10))
      end
    end
  end

  describe "#awaiting_wallet_refresh" do
    it "defaults to false" do
      contract.save!

      expect(contract.reload.awaiting_wallet_refresh).to be(false)
    end
  end

  describe "#update_awaiting_wallet_refresh!", versioning: true do
    subject(:update_flag) { contract.update_awaiting_wallet_refresh!(value) }

    let(:contract) { create(:contract, awaiting_wallet_refresh:, updated_at: 1.day.ago) }

    before { contract }

    context "when the contract is not flagged" do
      let(:awaiting_wallet_refresh) { false }
      let(:value) { true }

      it "flags the contract" do
        expect { update_flag }.to change { contract.reload.awaiting_wallet_refresh }.from(false).to(true)
      end

      it "keeps updated_at and adds no version" do
        expect { update_flag }.not_to change { [contract.reload.updated_at, contract.versions.count] }
      end
    end

    context "when the contract is flagged" do
      let(:awaiting_wallet_refresh) { true }
      let(:value) { false }

      it "clears the flag" do
        expect { update_flag }.to change { contract.reload.awaiting_wallet_refresh }.from(true).to(false)
      end

      it "keeps updated_at and adds no version" do
        expect { update_flag }.not_to change { [contract.reload.updated_at, contract.versions.count] }
      end
    end
  end

  describe "#flag_wallets_for_refresh", versioning: true do
    subject(:flag) { contract.flag_wallets_for_refresh(**options) }

    let(:contract) { create(:contract, awaiting_wallet_refresh:, updated_at: 1.day.ago) }
    let(:awaiting_wallet_refresh) { false }
    let(:options) { {} }
    let(:wallets_attributes) { [{}] }

    before do
      wallets_attributes.each do |attributes|
        create(:catalog_wallet, organization: contract.organization, customer: contract.customer, contract:, **attributes)
      end
    end

    context "with a live wallet" do
      it "returns true" do
        expect(flag).to be(true)
      end

      it "flags the contract without enqueueing a refresh" do
        expect { flag }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

        expect(contract.reload.awaiting_wallet_refresh).to be(true)
      end

      it "keeps updated_at and adds no version" do
        expect { flag }.not_to change { [contract.reload.updated_at, contract.versions.count] }
      end

      context "when only an unflagged contract is to be flagged" do
        let(:options) { {only_when_unflagged: true} }

        it "returns true" do
          expect(flag).to be(true)
        end

        it "flags the contract" do
          flag

          expect(contract.reload.awaiting_wallet_refresh).to be(true)
        end

        context "when another writer flagged the row after the contract was loaded" do
          subject(:flag) { loaded_contract.flag_wallets_for_refresh(only_when_unflagged: true) }

          let(:loaded_contract) { described_class.find(contract.id) }

          before do
            loaded_contract
            described_class.where(id: contract.id).update_all(awaiting_wallet_refresh: true) # rubocop:disable Rails/SkipsModelValidations
          end

          it "returns false" do
            expect(flag).to be(false)
          end
        end
      end

      context "when the contract is already flagged" do
        let(:awaiting_wallet_refresh) { true }

        it "returns true" do
          expect(flag).to be(true)
        end

        context "when only an unflagged contract is to be flagged" do
          let(:options) { {only_when_unflagged: true} }

          it "returns false" do
            expect(flag).to be(false)
          end

          it "reads nothing from the database" do
            expect(capture_sql { flag }).to eq([])
          end

          it "keeps the contract flagged" do
            flag

            expect(contract.reload.awaiting_wallet_refresh).to be(true)
          end
        end
      end
    end

    context "with only a terminated wallet" do
      let(:wallets_attributes) { [{terminated_at: Time.current}] }

      it "returns false" do
        expect(flag).to be(false)
      end

      it "leaves the contract unflagged" do
        flag

        expect(contract.reload.awaiting_wallet_refresh).to be(false)
      end
    end

    context "with only a deleted wallet" do
      let(:wallets_attributes) { [{deleted_at: Time.current}] }

      it "returns false" do
        expect(flag).to be(false)
      end

      it "leaves the contract unflagged" do
        flag

        expect(contract.reload.awaiting_wallet_refresh).to be(false)
      end
    end

    context "without a wallet" do
      let(:wallets_attributes) { [] }

      it "returns false" do
        expect(flag).to be(false)
      end

      it "leaves the contract unflagged" do
        flag

        expect(contract.reload.awaiting_wallet_refresh).to be(false)
      end
    end
  end

  describe "Scopes" do
    describe ".awaiting_wallet_refresh" do
      let(:flagged) { create(:contract, awaiting_wallet_refresh: true) }

      before do
        flagged
        create(:contract)
      end

      it "returns only the flagged contracts" do
        expect(described_class.awaiting_wallet_refresh).to eq([flagged])
      end
    end

    describe ".due_for_wallet_refresh" do
      let(:active) { create(:contract, awaiting_wallet_refresh: true) }
      let(:terminated) { create(:contract, :terminated, awaiting_wallet_refresh: true) }

      before do
        active
        terminated
      end

      it "returns the flagged active and terminated contracts" do
        expect(described_class.due_for_wallet_refresh).to match_array([active, terminated])
      end

      context "with an unflagged active contract" do
        before { create(:contract) }

        it "leaves it out" do
          expect(described_class.due_for_wallet_refresh).to match_array([active, terminated])
        end
      end

      context "with flagged contracts that are not active or terminated" do
        before do
          create(:contract, :draft, awaiting_wallet_refresh: true)
          create(:contract, :pending, awaiting_wallet_refresh: true)
          create(:contract, :canceled, awaiting_wallet_refresh: true)
        end

        it "leaves them out" do
          expect(described_class.due_for_wallet_refresh).to match_array([active, terminated])
        end
      end

      context "with a flagged contract whose customer has a tax error" do
        let(:customer) { create(:customer) }

        before do
          create(:contract, customer:, awaiting_wallet_refresh: true)
          create(:error_detail, owner: customer, error_code: :tax_error)
        end

        it "leaves it out" do
          expect(described_class.due_for_wallet_refresh).to match_array([active, terminated])
        end
      end

      context "with a flagged contract whose customer is discarded" do
        let(:customer) { create(:customer, deleted_at: Time.current) }

        before { create(:contract, customer:, awaiting_wallet_refresh: true) }

        it "leaves it out" do
          expect(described_class.due_for_wallet_refresh).to match_array([active, terminated])
        end
      end
    end

    describe ".eligible_for_billing" do
      let(:timestamp) { Time.utc(2026, 11, 15) }
      let(:active) { create(:contract, started_at: timestamp) }
      let(:terminated) { create(:contract, :terminated, started_at: timestamp - 1.month, terminated_at: timestamp) }

      before do
        active
        terminated
        create(:contract, started_at: timestamp + 1.second)
        create(:contract, :pending, started_at: timestamp)
        create(:contract, :canceled, started_at: timestamp)
      end

      it "includes started active and terminated contracts" do
        expect(described_class.eligible_for_billing(timestamp)).to contain_exactly(active, terminated)
      end
    end

    describe ".due_for_activation" do
      let(:timestamp) { Time.zone.parse("2026-09-30T00:00:00Z") }
      let(:catalog_plan) { create(:catalog_plan) }
      let(:due) { create(:contract, :pending, catalog_plan:, started_at: timestamp) }
      let(:not_yet) { create(:contract, :pending, catalog_plan:, started_at: timestamp + 1.second) }
      let(:active) { create(:contract, started_at: timestamp - 1.day) }

      before do
        due
        not_yet
        active
      end

      it "returns the pending contracts whose start has arrived" do
        expect(described_class.due_for_activation(timestamp)).to eq([due])
      end

      it "leaves out a draft whose start has arrived" do
        create(:contract, :draft, catalog_plan:, started_at: timestamp - 1.day)

        expect(described_class.due_for_activation(timestamp)).to eq([due])
      end

      context "without a plan" do
        let(:catalog_plan) { nil }

        it "leaves out a contract without any rate card" do
          expect(described_class.due_for_activation(timestamp)).to be_empty
        end

        it "returns it once it has a rate card" do
          create(:contract_rate_card, contract: due)

          expect(described_class.due_for_activation(timestamp)).to eq([due])
        end

        it "leaves it out when its rate cards were removed" do
          create(:contract_rate_card, contract: due).discard!

          expect(described_class.due_for_activation(timestamp)).to be_empty
        end
      end

      context "with sequential scans disabled" do
        around do |example|
          ActiveRecord::Base.connection.execute("SET enable_seqscan = off")
          example.run
        ensure
          ActiveRecord::Base.connection.execute("SET enable_seqscan = on")
        end

        # Refresh both joined tables so statistics left by earlier specs do not
        # make a customer-first plan look cheaper than the pending-start index.
        before { ActiveRecord::Base.connection.execute("ANALYZE contracts, customers") }

        # The relation the activation clock batches over.
        it "reads the pending start index" do
          relation = described_class.due_for_activation(timestamp).joins(:customer).where(customers: {deleted_at: nil})

          expect(relation.order(:id).limit(1000).explain.inspect).to include("index_contracts_on_started_at_pending")
        end
      end
    end

    describe ".due_for_termination" do
      let(:timestamp) { Time.zone.parse("2026-09-30T00:00:00Z") }

      it "returns the active contracts whose planned end has arrived" do
        due = create(:contract, started_at: timestamp - 1.month, ended_at: timestamp)
        create(:contract, started_at: timestamp - 1.month, ended_at: timestamp + 1.second)
        create(:contract, started_at: timestamp - 1.month)
        create(:contract, :terminated, started_at: timestamp - 1.month, ended_at: timestamp - 1.day)

        expect(described_class.due_for_termination(timestamp)).to eq([due])
      end

      it "returns the ended pending contracts without a plan nor a rate card, which never start" do
        dates = {started_at: timestamp - 1.month, ended_at: timestamp}
        waiting = create(:contract, :pending, catalog_plan: nil, **dates)
        with_removed_card = create(:contract, :pending, catalog_plan: nil, **dates)
        create(:contract_rate_card, contract: with_removed_card).discard!
        create(:contract, :pending, catalog_plan: nil, **dates, ended_at: timestamp + 1.second)
        create(:contract, :pending, catalog_plan: create(:catalog_plan), **dates)
        create(:contract, :draft, catalog_plan: nil, **dates)
        create(:contract_rate_card, contract: create(:contract, :pending, catalog_plan: nil, **dates))

        expect(described_class.due_for_termination(timestamp)).to match_array([waiting, with_removed_card])
      end
    end

    describe ".live" do
      it "returns only draft, pending and active contracts" do
        draft = create(:contract, :draft)
        pending = create(:contract, :pending)
        active = create(:contract)
        create(:contract, :terminated)
        create(:contract, :canceled)

        expect(described_class.live).to match_array([draft, pending, active])
      end
    end

    describe ".not_canceled" do
      let(:kept) { %i[draft pending active terminated].map { create(:contract, status: it) } }

      before do
        kept
        create(:contract, :canceled)
      end

      it "returns every contract but a canceled one" do
        expect(described_class.not_canceled).to match_array(kept)
      end
    end

    describe ".terminatable_by_external_id" do
      let(:organization) { create(:organization) }

      it "resolves to the live contract, ignoring terminated siblings" do
        create(:contract, :terminated, organization:, external_id: "reused", started_at: 2.months.ago)
        live = create(:contract, :pending, organization:, external_id: "reused")

        expect(organization.contracts.terminatable_by_external_id("reused")).to eq(live)
      end

      it "returns nil when only historical contracts share the id" do
        create(:contract, :terminated, organization:, external_id: "gone")

        expect(organization.contracts.terminatable_by_external_id("gone")).to be_nil
      end

      it "prefers the active contract over its pending replacement" do
        active = create(:contract, organization:, external_id: "reused", started_at: 1.month.ago)
        pending = create(:contract, :pending, organization:, external_id: "reused")

        expect(organization.contracts.terminatable_by_external_id("reused")).to eq(active)
        expect(pending.reload.status).to eq("pending")
      end

      it "prefers the pending contract over a draft" do
        pending = create(:contract, :pending, organization:, external_id: "reused", started_at: 1.day.from_now)
        create(:contract, :draft, organization:, external_id: "reused", started_at: 2.days.from_now)

        expect(organization.contracts.terminatable_by_external_id("reused")).to eq(pending)
      end
    end
  end
end
