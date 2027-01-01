# frozen_string_literal: true

require "rails_helper"

RSpec.describe Contracts::UpdateService do
  subject(:result) { described_class.call(contract:, params:) }

  let(:organization) { create(:organization, feature_flags: ["product_catalog"]) }
  let(:customer) { create(:customer, organization:) }
  let(:catalog_plan) { create(:catalog_plan, organization:) }
  let(:contract) { create(:contract, :pending, organization:, customer:, catalog_plan:) }

  let(:params) { {name: "Renamed", billing_anchor_date: "2026-03-01"} }

  it "updates the editable authoring fields" do
    expect(result).to be_success
    expect(contract.reload).to have_attributes(name: "Renamed", billing_anchor_date: Date.new(2026, 3, 1))
  end

  context "when the billing schedule is locked" do
    before { allow(Customers::LockService).to receive(:call).and_raise(BaseLockService::FailedToAcquireLock) }

    it "returns a concurrency failure without changing the contract" do
      expect { result }.not_to change { contract.reload.attributes }
      expect(result.error).to be_a(BaseService::LockAcquisitionFailure)
    end
  end

  it "publishes contract.updated after a successful update" do
    expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with("contract.updated", contract)

    expect(Utils::ActivityLog).to have_produced("contract.updated").with(contract).after_commit
  end

  ["draft", "active", nil].each do |status|
    context "with a #{status.inspect} status on a pending contract" do
      let(:params) { {name: "Renamed", status:} }

      it "refuses it without changing the contract or notifying" do
        expect { result }.not_to have_enqueued_job(SendWebhookJob)

        expect(result.error.messages).to eq(status: ["value_is_invalid"])
        expect(contract.reload.name).not_to eq("Renamed")
      end
    end
  end

  context "with the current status, as a client resends the contract it read" do
    let(:params) { {name: "Renamed", status: "pending"} }

    it "updates the contract" do
      expect(result).to be_success
      expect(contract.reload).to have_attributes(name: "Renamed", status: "pending")
    end

    context "when the contract is active" do
      let(:contract) { create(:contract, organization:, customer:, catalog_plan:) }
      let(:params) { {name: "Renamed", status: "active"} }

      it "does not treat the status as a locked field" do
        expect(result).to be_success
        expect(contract.reload.name).to eq("Renamed")
      end
    end
  end

  describe "currency" do
    let(:catalog_plan) { create(:catalog_plan, organization:, currency: "USD") }

    %i[draft pending active].each do |status|
      context "with the current currency on a #{status} contract" do
        let(:contract) { create(:contract, status, organization:, customer:, catalog_plan:) }
        let(:params) { {name: "Renamed", currency: "USD"} }

        it "updates the contract" do
          expect(result).to be_success
          expect(contract.reload).to have_attributes(name: "Renamed", currency: "USD")
        end
      end
    end

    Contract::STATUSES.keys.each do |status|
      context "with another currency on a #{status} contract" do
        let(:contract) { create(:contract, status, organization:, customer:, catalog_plan:) }
        let(:params) { {name: "Renamed", currency: "EUR"} }

        it "refuses it without changing the contract" do
          expect { result }.not_to change { contract.reload.attributes }
          expect(result.error.messages).to eq(currency: ["value_is_invalid"])
        end
      end
    end

    ["XXX", "", nil].each do |currency|
      context "with #{currency.inspect} as the currency" do
        let(:params) { {name: "Renamed", currency:} }

        it "refuses it without changing the contract" do
          expect { result }.not_to change { contract.reload.attributes }
          expect(result.error.messages).to eq(currency: ["value_is_invalid"])
        end
      end
    end

    context "when the contract has no stored currency" do
      let(:contract) { create(:contract, :pending, organization:, customer:, catalog_plan:, currency: nil) }

      it "compares with the plan's currency" do
        expect(described_class.call(contract:, params: {currency: "USD"})).to be_success
        expect(described_class.call(contract:, params: {currency: "EUR"}).error.messages).to eq(currency: ["value_is_invalid"])
      end
    end

    context "when an active contract is sent another plan with its currency" do
      let(:contract) { create(:contract, organization:, customer:, catalog_plan:) }
      let(:params) { {plan_code: create(:catalog_plan, organization:, currency: "EUR").code, currency:} }
      let(:currency) { "EUR" }

      it "refuses the currency, as the plan cannot change" do
        expect(result.error.messages).to eq(currency: ["value_is_invalid"])
      end

      context "with its current currency" do
        let(:currency) { "USD" }

        it "answers that the contract is locked" do
          expect(result.error.messages).to eq(contract: ["contract_locked"])
        end
      end
    end

    context "when the plan code is unknown" do
      let(:params) { {plan_code: "unknown", currency: "EUR"} }

      it "answers that the plan is not found" do
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("plan")
      end

      context "when the contract has no plan" do
        let(:contract) { create(:contract, :draft, organization:, customer:, currency: "USD") }

        it "answers that the plan is not found, not that the currency is invalid" do
          expect(result.error).to be_a(BaseService::NotFoundFailure)
          expect(result.error.resource).to eq("plan")
        end
      end
    end

    context "when the current plan is sent with another currency" do
      let(:contract) { create(:contract, :pending, organization:, customer:, catalog_plan:) }
      let(:params) { {name: "Renamed", plan_code: catalog_plan.code, currency: "EUR"} }

      it "refuses it without changing the contract" do
        expect { result }.not_to change { contract.reload.attributes }
        expect(result.error.messages).to eq(currency: ["value_is_invalid"])
      end
    end

    context "when the new plan's currency changes before it is locked" do
      let(:other_plan) { create(:catalog_plan, organization:, currency: "EUR") }
      let(:params) { {plan_code: other_plan.code, currency: "EUR"} }

      before do
        # Runs once the plan is loaded, and before it is locked.
        allow(PaymentMethods::ValidateService).to receive(:new).and_wrap_original do |original, *args, **kwargs|
          other_plan.update!(currency: "CAD")
          original.call(*args, **kwargs)
        end
      end

      it "compares the currency with the locked plan" do
        expect(result.error.messages).to eq(currency: ["currency_does_not_match"])
        expect(contract.reload.catalog_plan).to eq(catalog_plan)
      end
    end

    context "when changing the plan" do
      let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
      let(:other_plan) { create(:catalog_plan, organization:, currency: "EUR") }
      let(:rate_card) { create(:rate_card, organization:, currency: "EUR") }
      let(:params) { {plan_code: other_plan.code} }
      let(:old_wallet) { create(:catalog_wallet, organization:, contract:, customer:, currency: "USD") }
      let(:customer) { create(:customer, organization:, currency: "GBP") }

      before do
        old_wallet
        create(:plan_rate_card, organization:, catalog_plan: other_plan, rate_card:)
        create(:plan_wallet, organization:, catalog_plan: other_plan, currency: "EUR")
      end

      %i[draft pending].each do |status|
        context "when the contract is #{status}" do
          let(:contract) { create(:contract, status, organization:, customer:, catalog_plan:, started_at: 1.month.from_now) }

          it "takes the new plan's currency with its rate cards and wallets, and keeps it once the plan is removed" do
            expect(result).to be_success
            expect(contract.reload.read_attribute(:currency)).to eq("EUR")
            expect(contract.applied_rate_cards.sole.rate_card.currency).to eq("EUR")
            expect(contract.wallets.sole.currency).to eq("EUR")
            expect(old_wallet.reload).to be_discarded

            expect(described_class.call(contract:, params: {plan_code: nil})).to be_success
            expect(contract.reload.catalog_plan).to be_nil
            expect(contract.read_attribute(:currency)).to eq("EUR")
          end
        end
      end

      context "when the contract had no plan" do
        let(:catalog_plan) { nil }
        let(:contract) { create(:contract, :pending, organization:, customer:, currency: "USD") }

        it "takes the plan's currency" do
          expect(result).to be_success
          expect(contract.reload.read_attribute(:currency)).to eq("EUR")
        end
      end

      context "with the new plan's currency" do
        let(:params) { super().merge(currency: "EUR") }

        it "changes the plan and the currency" do
          expect(result).to be_success
          expect(contract.reload).to have_attributes(catalog_plan: other_plan, currency: "EUR")
        end
      end

      ["USD", nil].each do |currency|
        context "with #{currency.inspect} as the currency" do
          let(:params) { super().merge(name: "Renamed", currency:) }

          it "refuses the change and leaves the contract, its cards and its wallets" do
            expect { result }.not_to change { [contract.reload.attributes, contract.applied_rate_cards.ids, contract.wallets.ids] }
            expect(result.error.messages).to eq(currency: ["currency_does_not_match"])
          end
        end
      end

      context "when the plan is removed" do
        let(:params) { {plan_code: nil} }

        it "keeps the stored currency" do
          expect(result).to be_success
          expect(contract.reload.read_attribute(:currency)).to eq("USD")
        end

        context "with another currency" do
          let(:params) { super().merge(currency: "GBP") }

          it "refuses it and keeps the plan" do
            expect(result.error.messages).to eq(currency: ["value_is_invalid"])
            expect(contract.reload.catalog_plan).to eq(catalog_plan)
          end
        end

        context "when the contract has no stored currency" do
          let(:contract) { create(:contract, :pending, organization:, customer:, catalog_plan:, currency: nil) }

          it "stores the removed plan's currency, not the customer's" do
            expect(result).to be_success
            expect(contract.reload.read_attribute(:currency)).to eq("USD")
          end
        end
      end
    end
  end

  describe "sync_from_plan" do
    let(:params) { {name: "Renamed", sync_from_plan:} }

    %i[draft pending active].each do |status|
      context "when the contract is #{status}" do
        {true => false, false => true}.each do |current, other|
          context "when it is #{current}" do
            let(:contract) { create(:contract, status, organization:, customer:, catalog_plan:, sync_from_plan: current) }

            context "with the current value, as a client resends the contract it read" do
              let(:sync_from_plan) { current }

              it "updates the contract and keeps it" do
                expect(result).to be_success
                expect(contract.reload).to have_attributes(name: "Renamed", sync_from_plan: current)
              end
            end

            context "with the other value" do
              let(:sync_from_plan) { other }

              if status == :active
                it "refuses it, as the contract is signed" do
                  expect { result }.not_to change { contract.reload.attributes }
                  expect(result.error.messages).to eq(contract: ["contract_locked"])
                end
              else
                it "changes it and notifies" do
                  expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with("contract.updated", contract)
                  expect(result).to be_success
                  expect(contract.reload).to have_attributes(name: "Renamed", status: status.to_s, sync_from_plan: other, catalog_plan:)
                end
              end
            end

            [nil, "maybe"].each do |value|
              context "with #{value.inspect}" do
                let(:sync_from_plan) { value }

                it "refuses it and leaves the contract" do
                  expect { result }.not_to change { contract.reload.attributes }
                  expect(result.error.messages).to eq(sync_from_plan: ["value_is_invalid"])
                end
              end
            end
          end
        end
      end
    end

    context "when the contract stops following its plan" do
      let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
      let(:contract) { create(:contract, :draft, organization:, customer:, catalog_plan:) }
      let(:sync_from_plan) { false }
      let(:plan_tax) { create(:tax, organization:) }
      let(:own_tax) { create(:tax, organization:) }
      let(:feature) { create(:feature, organization:) }
      let(:card) { create(:contract_rate_card, organization:, contract:, rate_card: create(:rate_card, organization:)) }
      let(:wallet) { create(:catalog_wallet, organization:, contract:, customer:) }

      before do
        create(:plan_applied_tax, :catalog_plan, organization:, catalog_plan:, tax: plan_tax)
        create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature:)
        # The plan's own card and wallet, which the contract must not get.
        create(:plan_rate_card, organization:, catalog_plan:, rate_card: create(:rate_card, organization:))
        create(:plan_wallet, organization:, catalog_plan:)
        card
        wallet
      end

      it "copies the plan's taxes and entitlements, and keeps its rate cards, wallets and currency" do
        expect { result }.not_to change { contract.reload.currency }
        expect(result).to be_success
        expect(contract.reload).to have_attributes(synced_plan: nil, taxes: [plan_tax], applied_rate_cards: [card], wallets: [wallet])
        expect(contract.entitlements.sole.feature).to eq(feature)
      end

      context "with a new start" do
        let(:params) { super().merge(started_at: "2027-03-01T00:00:00Z") }

        it "moves its rate cards to it" do
          expect(result).to be_success
          expect(contract.reload).to have_attributes(sync_from_plan: false, applied_rate_cards: [card])
          expect(card.reload.effective_date).to eq(Time.utc(2027, 3, 1))
        end
      end

      it "locks the plan FOR SHARE, as its taxes and entitlements must not change during the copy" do
        expect(capture_sql { result }).to include(a_string_matching(/FROM "catalog_plans".* FOR SHARE\z/))
      end

      context "when it was created by a version older than the column" do
        let(:contract) { create(:contract, :draft, organization:, customer:, catalog_plan:, sync_from_plan: nil) }

        it "stops following it" do
          expect(result).to be_success
          expect(contract.reload).to have_attributes(sync_from_plan: false, taxes: [plan_tax])
        end
      end

      context "when it has its own taxes" do
        before { create(:contract_applied_tax, organization:, contract:, tax: own_tax) }

        it "keeps them, as they already replaced the plan's" do
          expect(result).to be_success
          expect(contract.reload.taxes).to eq([own_tax])
        end
      end

      {"some" => :own_tax, "no" => nil}.each do |label, tax|
        context "with #{label} tax codes" do
          let(:params) { super().merge(tax_codes: tax ? [send(tax).code] : []) }

          it "applies those instead of the plan's" do
            expect(result).to be_success
            expect(contract.reload.taxes).to eq(tax ? [send(tax)] : [])
          end
        end
      end

      context "when it overrides and removes entitlements of its plan" do
        let(:max) { create(:privilege, organization:, feature:, code: "max", value_type: "integer") }
        let(:min) { create(:privilege, organization:, feature:, code: "min", value_type: "integer") }
        let(:removed_feature) { create(:feature, organization:) }

        def granted
          Entitlement::SubscriptionEntitlement.for_contract(Contract.find(contract.id))
            .to_h { |entitlement| [entitlement.code, entitlement.privileges.to_h { [it.code, it.value] }] }
        end

        before do
          plan_entitlement = catalog_plan.entitlements.sole
          create(:entitlement_value, organization:, entitlement: plan_entitlement, privilege: max, value: "10")
          create(:entitlement_value, organization:, entitlement: plan_entitlement, privilege: min, value: "1")
          create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: removed_feature)
          own_entitlement = create(:entitlement, :contract, organization:, contract:, feature:)
          create(:entitlement_value, organization:, entitlement: own_entitlement, privilege: max, value: "50")
          create(:subscription_feature_removal, :contract, organization:, contract:, entitlement_feature_id: removed_feature.id)
        end

        it "grants what it did" do
          expect { result }.not_to change { granted }.from(feature.code => {"max" => "50", "min" => "1"})
          expect(result).to be_success
        end
      end
    end

    context "when the contract follows its plan again" do
      let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
      let(:contract) { create(:contract, :draft, organization:, customer:, catalog_plan:, sync_from_plan: false) }
      let(:sync_from_plan) { true }
      let(:rate_card) { create(:rate_card, organization:) }
      let(:old_card) { create(:contract_rate_card, organization:, contract:, rate_card: create(:rate_card, organization:)) }
      let(:old_wallet) { create(:catalog_wallet, organization:, contract:, customer:, code: "old") }
      let(:old_entitlement) { create(:entitlement, :contract, organization:, contract:, feature: create(:feature, organization:)) }

      before do
        create(:rate_phase, organization:, plan_rate_card: create(:plan_rate_card, organization:, catalog_plan:, rate_card:, units: 3), code: "intro", position: 1)
        create(:plan_wallet, organization:, catalog_plan:, code: "credits")
        create(:contract_applied_tax, organization:, contract:, tax: create(:tax, organization:))
        [old_card, old_wallet, old_entitlement]
      end

      it "replaces its rate cards and wallets with the plan's current ones, and drops its taxes and entitlements" do
        expect(result).to be_success
        expect(contract.reload).to have_attributes(synced_plan: catalog_plan, taxes: [], entitlements: [])
        card = contract.applied_rate_cards.sole
        expect(card).to have_attributes(rate_card:, rate_phases: [have_attributes(code: "intro")])
        expect(card.terms.sole.units).to eq(3)
        expect(contract.wallets.sole.code).to eq("credits")
        expect([old_card, old_wallet, old_entitlement].map(&:reload)).to all(be_discarded)
      end

      it "keeps its status, start date and currency" do
        expect { result }.not_to change { contract.reload.slice(:status, :started_at, :currency) }
        expect(result).to be_success
      end

      it "locks the plan FOR KEY SHARE, so that its edits don't wait" do
        expect(capture_sql { result }).to include(a_string_matching(/FROM "catalog_plans".* FOR KEY SHARE\z/))
      end

      context "with tax codes" do
        let(:own_tax) { create(:tax, organization:) }
        let(:params) { super().merge(tax_codes: [own_tax.code]) }

        it "gives the contract those taxes" do
          expect(result).to be_success
          expect(contract.reload.taxes).to eq([own_tax])
        end
      end

      context "with a new start" do
        let(:params) { super().merge(started_at: "2027-03-01T00:00:00Z") }

        it "seeds the new rate cards from it" do
          expect(result).to be_success
          expect(contract.reload.started_at).to eq(Time.utc(2027, 3, 1))
          expect(contract.applied_rate_cards.sole.effective_date).to eq(Time.utc(2027, 3, 1))
        end
      end

      context "when the plan was deleted" do
        before { CatalogPlans::DestroyService.call!(catalog_plan: CatalogPlan.find(catalog_plan.id)) }

        [{}, {resend: true}].each do |options|
          context(options[:resend] ? "with the plan code" : "without the plan code") do
            let(:params) { options[:resend] ? super().merge(plan_code: catalog_plan.code) : super() }

            it "refuses it and keeps the contract as it is" do
              expect { result }.not_to change { [contract.reload.attributes, contract.applied_rate_cards.ids, contract.wallets.ids] }
              expect(result.error.messages).to eq(sync_from_plan: ["value_is_invalid"])
            end
          end
        end
      end
    end

    context "when a contract that follows its plan was edited, with true again" do
      let(:contract) { create(:contract, :draft, organization:, customer:, catalog_plan:) }
      let(:sync_from_plan) { true }
      let(:card) { create(:contract_rate_card, organization:, contract:, rate_card: create(:rate_card, organization:)) }
      let(:entitlement) { create(:entitlement, :contract, organization:, contract:, feature: create(:feature, organization:)) }

      before { [card, entitlement] }

      it "keeps the edits" do
        expect(result).to be_success
        expect(contract.reload).to have_attributes(applied_rate_cards: [card], entitlements: [entitlement])
      end
    end

    context "when the contract has no plan" do
      let(:contract) { create(:contract, :draft, organization:, customer:) }

      context "with true" do
        let(:sync_from_plan) { true }

        it "refuses it, as there is nothing to follow" do
          expect { result }.not_to change { contract.reload.attributes }
          expect(result.error.messages).to eq(sync_from_plan: ["value_is_invalid"])
        end
      end

      context "with false" do
        let(:sync_from_plan) { false }

        it "accepts it and stores nothing" do
          expect(result).to be_success
          expect(contract.reload.sync_from_plan).to be_nil
        end
      end
    end

    context "when the contract was created by a version older than the column" do
      let(:contract) { create(:contract, :pending, organization:, customer:, catalog_plan:, sync_from_plan: nil) }
      let(:sync_from_plan) { true }

      it "reads it as following its plan" do
        expect(result).to be_success
      end
    end

    context "when changing the plan" do
      let(:other_plan) { create(:catalog_plan, organization:) }
      let(:params) { {plan_code: other_plan.code} }
      let(:old_tax) { create(:tax, organization:) }
      let(:new_tax) { create(:tax, organization:) }
      let(:new_feature) { create(:feature, organization:) }
      let(:old_entitlement) { create(:entitlement, :contract, organization:, contract:, feature: create(:feature, organization:)) }
      let(:old_value) { create(:entitlement_value, organization:, entitlement: old_entitlement, privilege: create(:privilege, organization:, feature: old_entitlement.feature)) }

      before do
        create(:contract_applied_tax, organization:, contract:, tax: old_tax)
        old_value
        create(:plan_applied_tax, :catalog_plan, organization:, catalog_plan: other_plan, tax: new_tax)
        create(:entitlement, :catalog_plan, organization:, catalog_plan: other_plan, feature: new_feature)
      end

      context "when the contract follows its plan" do
        it "follows the new one, and keeps its own taxes and entitlements" do
          expect(result).to be_success
          expect(contract.reload).to have_attributes(synced_plan: other_plan, sync_from_plan: true, taxes: [old_tax], entitlements: [old_entitlement])
        end

        it "locks the new plan FOR KEY SHARE, so that its edits don't wait" do
          expect(capture_sql { result }).to include(a_string_matching(/FROM "catalog_plans".* FOR KEY SHARE\z/))
        end

        context "with false" do
          let(:params) { super().merge(sync_from_plan: false) }

          it "copies the new plan's entitlements next to its own, and keeps its own taxes" do
            expect(result).to be_success
            expect(contract.reload).to have_attributes(catalog_plan: other_plan, sync_from_plan: false, taxes: [old_tax])
            expect(contract.entitlements.map(&:feature)).to match_array([old_entitlement.feature, new_feature])
          end

          context "when the contract has no taxes of its own" do
            before { contract.applied_taxes.destroy_all }

            it "copies the new plan's taxes" do
              expect(result).to be_success
              expect(contract.reload).to have_attributes(catalog_plan: other_plan, sync_from_plan: false, taxes: [new_tax])
            end
          end
        end
      end

      context "when the contract doesn't follow its plan" do
        let(:contract) { create(:contract, :draft, organization:, customer:, catalog_plan:, sync_from_plan: false) }

        context "with true" do
          let(:params) { super().merge(sync_from_plan: true) }

          it "follows the new plan, without its copies" do
            expect(result).to be_success
            expect(contract.reload).to have_attributes(synced_plan: other_plan, taxes: [], entitlements: [])
          end
        end

        it "replaces its copies with the new plan's, and still follows none" do
          expect(result).to be_success
          expect(contract.reload).to have_attributes(catalog_plan: other_plan, sync_from_plan: false, taxes: [new_tax])
          expect(contract.entitlements.sole.feature).to eq(new_feature)
          expect(Entitlement::EntitlementValue.with_discarded.find(old_value.id)).to be_discarded
        end

        context "with tax codes" do
          let(:params) { super().merge(tax_codes: [old_tax.code]) }

          it "gives the contract those taxes instead of the new plan's" do
            expect(result).to be_success
            expect(contract.reload.taxes).to eq([old_tax])
          end
        end

        context "with empty tax codes" do
          let(:params) { super().merge(tax_codes: []) }

          it "leaves the contract without taxes instead of the new plan's" do
            expect(result).to be_success
            expect(contract.reload.taxes).to be_empty
          end
        end

        it "locks the new plan FOR SHARE, as its taxes and entitlements must not change during the copy" do
          expect(capture_sql { result }).to include(a_string_matching(/FROM "catalog_plans".* FOR SHARE\z/))
        end

        context "when the plan is removed" do
          let(:params) { {plan_code: nil} }

          it "leaves it none of its copies" do
            expect(result).to be_success
            expect(contract.reload).to have_attributes(catalog_plan: nil, sync_from_plan: nil, taxes: [], entitlements: [])
          end
        end

        context "when the current plan is resent" do
          let(:params) { {plan_code: catalog_plan.code, sync_from_plan: false} }

          it "keeps its copies" do
            expect(result).to be_success
            expect(contract.reload).to have_attributes(taxes: [old_tax], entitlements: [old_entitlement])
          end

          it "keeps them once the plan is deleted" do
            CatalogPlans::DestroyService.call!(catalog_plan: CatalogPlan.find(catalog_plan.id))

            expect(result).to be_success
            expect(contract.reload).to have_attributes(catalog_plan:, taxes: [old_tax], entitlements: [old_entitlement])
          end
        end
      end

      context "when the contract had no plan" do
        let(:contract) { create(:contract, :draft, organization:, customer:) }

        it "follows the plan, and keeps its own taxes and entitlements" do
          expect(result).to be_success
          expect(contract.reload).to have_attributes(synced_plan: other_plan, sync_from_plan: true, taxes: [old_tax], entitlements: [old_entitlement])
        end

        context "with true" do
          let(:params) { super().merge(sync_from_plan: true) }

          it "accepts it" do
            expect(result).to be_success
            expect(contract.reload.synced_plan).to eq(other_plan)
          end
        end

        context "with false" do
          let(:params) { super().merge(sync_from_plan: false) }

          it "takes the plan without following it, and keeps its own taxes and entitlements" do
            expect(result).to be_success
            expect(contract.reload).to have_attributes(catalog_plan: other_plan, sync_from_plan: false, taxes: [old_tax])
            expect(contract.entitlements.map(&:feature)).to match_array([old_entitlement.feature, new_feature])
          end

          context "when the contract has no taxes of its own" do
            before { contract.applied_taxes.destroy_all }

            it "copies the new plan's taxes" do
              expect(result).to be_success
              expect(contract.reload).to have_attributes(catalog_plan: other_plan, sync_from_plan: false, taxes: [new_tax])
            end
          end
        end
      end

      context "when the plan is removed with true" do
        let(:params) { {plan_code: nil, sync_from_plan: true} }

        it "refuses it, as there is nothing left to follow" do
          expect { result }.not_to change { contract.reload.attributes }
          expect(result.error.messages).to eq(sync_from_plan: ["value_is_invalid"])
        end
      end

      context "when the plan is unknown" do
        let(:params) { {plan_code: "unknown", sync_from_plan: false} }

        it "answers for the plan" do
          expect(result.error).to be_a(BaseService::NotFoundFailure)
          expect(result.error.resource).to eq("plan")
        end
      end
    end
  end

  context "when no serialized fields change" do
    let(:params) { {} }

    it "publishes contract.updated after a no-op update" do
      expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with("contract.updated", contract)
      expect(Utils::ActivityLog).to have_produced("contract.updated").with(contract).after_commit
    end
  end

  it "sets the window dates in the customer timezone" do
    travel_to(Time.zone.parse("2026-10-15T00:00:00"))

    result = described_class.call(contract:, params: {started_at: "2026-11-01T00:00:00", ended_at: "2026-12-01T00:00:00"})

    expect(result).to be_success
    expect(contract.reload.started_at).to eq(Time.zone.parse("2026-11-01T00:00:00"))
    expect(contract.ended_at).to eq(Time.zone.parse("2026-12-01T00:00:00"))
  end

  context "when the contract is active" do
    let(:contract) { create(:contract, organization:, customer:, catalog_plan:) }
    let(:billing_entity) { create(:billing_entity, organization:) }
    let(:params) do
      {
        name: "Renamed",
        purchase_order_number: "PO-42",
        ended_at: "2027-01-01T00:00:00Z",
        billing_entity_id: billing_entity.id,
        consolidate_invoice: false,
        payment_method: {payment_method_type: "manual"}
      }
    end

    around { |example| travel_to(Time.zone.parse("2026-10-01T00:00:00Z")) { example.run } }

    it "updates the fields that stay editable" do
      expect(result).to be_success
      expect(contract.reload).to have_attributes(
        name: "Renamed",
        purchase_order_number: "PO-42",
        billing_entity:,
        consolidate_invoice: false
      )
      expect(contract).to be_payment_method_type_manual
      expect(contract.ended_at).to eq(Time.zone.parse("2027-01-01T00:00:00Z"))
    end

    context "when the form resends the locked fields unchanged" do
      let(:started_at) { Time.zone.parse("2026-09-01T03:30:00.123456Z") }
      let(:contract) { create(:contract, organization:, customer:, catalog_plan:, started_at:) }
      let(:params) do
        {
          name: "Renamed",
          plan_code: catalog_plan.code,
          started_at: "2026-09-01T03:30:00Z",
          billing_anchor_date: contract.effective_billing_anchor_date.iso8601
        }
      end

      it "accepts the edit without writing the locked fields back" do
        expect(result).to be_success
        expect(contract.reload).to have_attributes(name: "Renamed", started_at:, billing_anchor_date: nil)
      end
    end

    context "without a plan" do
      let(:catalog_plan) { nil }

      [nil, ""].each do |plan_code|
        context "with #{plan_code.inspect} as the plan code" do
          let(:params) { {name: "Renamed", plan_code:} }

          it "accepts the edit" do
            expect(result).to be_success
            expect(contract.reload.name).to eq("Renamed")
          end
        end
      end
    end

    context "when the form resends the code of the plan it has since discarded" do
      let(:params) { {name: "Renamed", plan_code: catalog_plan.code} }

      before { catalog_plan.discard! }

      it "accepts the edit" do
        expect(result).to be_success
        expect(contract.reload.name).to eq("Renamed")
      end

      context "with the current sync_from_plan" do
        let(:params) { super().merge(sync_from_plan: true) }

        it "accepts the edit" do
          expect(result).to be_success
          expect(contract.reload.name).to eq("Renamed")
        end
      end
    end

    describe "end date" do
      let(:ended_at) { Time.zone.parse("2027-01-01T00:00:00Z") }
      let(:contract) { create(:contract, organization:, customer:, catalog_plan:, ended_at:) }

      context "when bringing it forward" do
        let(:params) { {ended_at: "2026-12-01T00:00:00Z"} }

        it "updates it" do
          expect(result).to be_success
          expect(contract.reload.ended_at).to eq(Time.zone.parse("2026-12-01T00:00:00Z"))
        end
      end

      context "when resending it unchanged" do
        let(:params) { {name: "Renamed", ended_at: "2027-01-01T00:00:00Z"} }

        it "accepts the edit" do
          expect(result).to be_success
          expect(contract.reload.name).to eq("Renamed")
        end
      end

      context "when resending one that has already passed" do
        let(:ended_at) { Time.zone.parse("2026-09-30T00:00:00Z") }
        let(:contract) { create(:contract, organization:, customer:, catalog_plan:, started_at: Time.zone.parse("2026-09-01T00:00:00Z"), ended_at:) }
        let(:params) { {name: "Renamed", ended_at: "2026-09-30T00:00:00Z"} }

        it "accepts the edit" do
          expect(result).to be_success
          expect(contract.reload.name).to eq("Renamed")
        end
      end

      context "when setting one that has already passed" do
        let(:params) { {ended_at: "2026-09-15T00:00:00Z"} }

        it "rejects it" do
          expect(result).not_to be_success
          expect(result.error.messages[:ended_at]).to eq(["already_ended"])
          expect(contract.reload.ended_at).to eq(ended_at)
        end
      end

      context "when moving it later" do
        let(:params) { {ended_at: "2027-02-01T00:00:00Z"} }

        it "updates it" do
          expect(result).to be_success
          expect(contract.reload.ended_at).to eq(Time.zone.parse("2027-02-01T00:00:00Z"))
        end
      end

      context "when clearing it" do
        let(:params) { {ended_at: nil} }

        it "clears it" do
          expect(result).to be_success
          expect(contract.reload.ended_at).to be_nil
        end
      end

      context "with a card added with a start on or after the end" do
        let(:customer) { create(:customer, organization:, timezone: "UTC") }
        let(:ended_at) { Time.utc(2026, 12, 14, 23, 59) }
        let(:contract) { create(:contract, organization:, customer:, started_at: Time.utc(2026, 9, 1), ended_at:) }
        let(:rate_card) { create(:rate_card, :advance, organization:, product: create(:product, :fixed, organization:)) }
        let(:dormant_card) do
          create(:contract_rate_card, organization:, contract:, rate_card:, billing_timezone: "UTC",
            effective_date: Date.new(2026, 12, 15), billing_anchor_date: Date.new(2026, 9, 1))
        end
        let(:stopped_card) do
          create(:contract_rate_card, organization:, contract:, billing_timezone: "UTC",
            effective_date: Date.new(2026, 9, 1), billing_anchor_date: Date.new(2026, 9, 1),
            rate_card: create(:rate_card, :advance, organization:, product: create(:product, :fixed, organization:)))
        end
        let(:now) { Time.utc(2026, 12, 15, 0, 2) }
        let(:params) { {ended_at: "2027-03-01T00:00:00Z"} }

        before do
          travel_to(now)
          [rate_card, stopped_card.rate_card].each { create(:rate_card_rate, organization:, rate_card: it, effective_from: Time.utc(2026, 1, 1)) }
          # As the create service leaves a card starting after the end, and the clock one it stopped.
          ContractRateCards::ResetBillingClockService.call!(contract_rate_card: dormant_card)
          stopped_card.update!(next_billing_at: nil)
        end

        it "starts its clock from its start and schedules its due cycle after commit" do
          expect { result }.to have_enqueued_job_after_commit(BillingOperations::ScheduleJob).with(customer.id)
          expect(dormant_card.reload.next_billing_at).to eq(Time.utc(2026, 12, 15))
          # A clock stopped at the previous end is not restarted here.
          expect(stopped_card.reload.next_billing_at).to be_nil
        end

        context "when the end moves later but still before its start" do
          let(:now) { Time.utc(2026, 12, 10) }
          let(:params) { {ended_at: "2026-12-14T23:59:30Z"} }

          it "leaves it without a clock" do
            expect { result }.not_to have_enqueued_job(BillingOperations::ScheduleJob)
            expect(dormant_card.reload.next_billing_at).to be_nil
          end
        end

        context "when only the name changes" do
          let(:now) { Time.utc(2026, 12, 10) }
          let(:params) { {name: "Renamed"} }

          it "doesn't look for cards to start" do
            contract

            expect(capture_sql { result }.grep(/FROM "contract_rate_cards"/)).to be_empty
            expect(result).to be_success
          end
        end

        context "when the end moves earlier" do
          let(:now) { Time.utc(2026, 12, 10) }
          let(:params) { {ended_at: "2026-12-12T00:00:00Z"} }

          it "leaves it without a clock" do
            expect(result).to be_success
            expect(dormant_card.reload.next_billing_at).to be_nil
          end
        end

        context "with a billing-cycle credit allocation on its product" do
          let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
          let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, contract:) }
          let(:credit_allocation) { create(:catalog_wallet_credit_allocation, organization:, catalog_wallet:, product: rate_card.product) }

          before { credit_allocation }

          it "grants from its first cycle, after commit" do
            expect { result }.to have_enqueued_job_after_commit(CatalogWallets::SettleDueGrantsJob).with(catalog_wallet.id)
            expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 12, 15))
          end
        end
      end
    end

    context "when changing the plan" do
      let(:other_plan) { create(:catalog_plan, organization:) }
      let(:params) { {name: "Renamed", plan_code: other_plan.code} }

      it "rejects the edit as locked and changes nothing" do
        expect(result).not_to be_success
        expect(result.error.messages[:contract]).to eq(["contract_locked"])
        expect(contract.reload).to have_attributes(name: nil, catalog_plan:)
      end
    end

    {
      billing_anchor_date: "2026-03-01",
      started_at: "2026-03-01T00:00:00Z"
    }.each do |field, value|
      context "when changing #{field}" do
        let(:params) { {name: "Renamed"}.merge(field => value) }

        it "rejects the edit as locked and changes nothing" do
          expect(result).not_to be_success
          expect(result.error.messages[:contract]).to eq(["contract_locked"])
          expect(contract.reload.name).to be_nil
        end
      end
    end
  end

  %i[terminated canceled].each do |status|
    context "when the contract is #{status}" do
      let(:contract) { create(:contract, status, organization:, customer:, catalog_plan:) }
      let(:params) { {name: "Renamed"} }

      it "rejects any edit as locked" do
        expect(result).not_to be_success
        expect(result.error.messages[:contract]).to eq(["contract_locked"])
        expect(contract.reload.name).to be_nil
      end

      [true, false].each do |sync_from_plan|
        context "with sync_from_plan changed to #{!sync_from_plan}" do
          let(:contract) { create(:contract, status, organization:, customer:, catalog_plan:, sync_from_plan:) }
          let(:params) { {sync_from_plan: !sync_from_plan} }

          it "refuses it and leaves the contract" do
            expect { result }.not_to change { contract.reload.attributes }
            expect(result.error.messages).to eq(contract: ["contract_locked"])
          end
        end
      end
    end
  end

  context "when the contract is missing" do
    let(:contract) { nil }

    it "returns a not found failure" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::NotFoundFailure)
    end
  end

  context "with invoice custom sections" do
    let(:section) { create(:invoice_custom_section, organization:) }
    let(:params) { {invoice_custom_section: {invoice_custom_section_ids: [section.id]}} }

    it "attaches the sections to the contract" do
      expect(result).to be_success
      expect(contract.reload.selected_invoice_custom_sections).to eq([section])
    end
  end

  context "when changing the invoice custom sections of an active contract" do
    let(:contract) { create(:contract, organization:, customer:, catalog_plan:) }
    let(:section) { create(:invoice_custom_section, organization:) }
    let(:params) { {invoice_custom_section: {invoice_custom_section_ids: [section.id]}} }

    it "attaches them, as an administrative field" do
      expect(result).to be_success
      expect(contract.reload.selected_invoice_custom_sections).to eq([section])
    end
  end

  context "when an active contract sends sections with a locked field" do
    let(:contract) { create(:contract, organization:, customer:, catalog_plan:) }
    let(:section) { create(:invoice_custom_section, organization:) }
    let(:params) { {billing_anchor_date: "2026-03-01", invoice_custom_section: {invoice_custom_section_ids: [section.id]}} }

    it "rejects the edit and attaches nothing" do
      expect(result.error.messages[:contract]).to eq(["contract_locked"])
      expect(contract.reload.selected_invoice_custom_sections).to be_empty
    end
  end

  context "when a terminated contract sends sections" do
    let(:contract) { create(:contract, :terminated, organization:, customer:, catalog_plan:) }
    let(:section) { create(:invoice_custom_section, organization:) }
    let(:params) { {invoice_custom_section: {invoice_custom_section_ids: [section.id]}} }

    it "rejects the edit" do
      expect(result.error.messages[:contract]).to eq(["contract_locked"])
      expect(contract.reload.selected_invoice_custom_sections).to be_empty
    end
  end

  context "with tax codes" do
    let(:tax) { create(:tax, organization:) }
    let(:old_tax) { create(:tax, organization:) }
    let(:params) { {tax_codes: [tax.code]} }

    before { create(:contract_applied_tax, contract:, tax: old_tax) }

    it "replaces the contract's taxes and dates the contract" do
      expect { result }.to change { contract.reload.updated_at }

      expect(result).to be_success
      expect(contract.taxes).to eq([tax])
    end

    it "flags the contract's draft invoices for refresh after commit" do
      expect { result }.to have_enqueued_job_after_commit(Contracts::FlagDraftInvoicesForRefreshJob).with(contract.id)
    end

    context "when the taxes are unchanged" do
      let(:params) { {tax_codes: [old_tax.code]} }

      before { create(:catalog_wallet, organization:, customer:, contract:) }

      it "neither dates the contract nor refreshes its drafts and wallets" do
        expect { result }.not_to change { contract.reload.attributes }

        expect(result).to be_success
        expect(Contracts::FlagDraftInvoicesForRefreshJob).not_to have_been_enqueued
        expect(CatalogWallets::RefreshJob).not_to have_been_enqueued
      end
    end

    context "when the contract has wallets" do
      before { create(:catalog_wallet, organization:, customer:, contract:) }

      it "flags the contract and enqueues the refresh of its wallets after commit" do
        expect { result }.to have_enqueued_job_after_commit(CatalogWallets::RefreshJob).with(contract)

        expect(contract.reload.awaiting_wallet_refresh).to be(true)
      end
    end

    context "when the contract has no wallet" do
      it "does not refresh wallets" do
        expect(result).to be_success
        expect(contract.reload.awaiting_wallet_refresh).to be(false)
        expect(CatalogWallets::RefreshJob).not_to have_been_enqueued
      end
    end

    context "when the tax codes are a string" do
      let(:params) { {name: "Renamed", tax_codes: tax.code} }

      it "refuses them and changes nothing" do
        expect(result.error.messages).to eq(tax_codes: ["value_is_invalid"])
        expect(contract.reload).to have_attributes(name: nil, taxes: [old_tax])
      end
    end

    context "when the tax codes are empty" do
      let(:params) { {tax_codes: []} }

      it "removes the contract's taxes" do
        expect(result).to be_success
        expect(contract.reload.taxes).to be_empty
      end
    end

    context "when the tax codes are omitted" do
      let(:params) { {name: "Renamed"} }

      it "keeps the contract's taxes" do
        expect(result).to be_success
        expect(contract.reload.taxes).to eq([old_tax])
      end
    end

    context "when the tax codes are null" do
      let(:params) { {tax_codes: nil} }

      it "keeps the contract's taxes" do
        expect(result).to be_success
        expect(contract.reload.taxes).to eq([old_tax])
      end
    end

    context "when a tax code is unknown" do
      let(:params) { {name: "Renamed", tax_codes: [tax.code, "unknown"]} }

      it "changes nothing" do
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("tax")
        expect(contract.reload).to have_attributes(name: nil, taxes: [old_tax])
      end
    end

    context "when the contract is active" do
      let(:contract) { create(:contract, organization:, customer:, catalog_plan:) }
      let(:invoice) { create(:invoice, :draft, organization:, customer:) }

      before do
        contract_rate_card = create(:contract_rate_card, organization:, contract:)
        rate_card_rate = create(:rate_card_rate, organization:, rate_card: contract_rate_card.rate_card)
        create(:product_fee, organization:, invoice:, contract:, contract_rate_card:, rate_card_rate:)
      end

      it "replaces them, as an administrative field" do
        expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with("contract.updated", contract)

        expect(result).to be_success
        expect(contract.reload.taxes).to eq([tax])
      end

      # A refresh locks the invoice row before its fees reference the contract.
      it "leaves the draft invoices to a job, writing none under the contract lock" do
        expect { result }.to have_enqueued_job_after_commit(Contracts::FlagDraftInvoicesForRefreshJob).with(contract.id)

        expect(invoice.reload.ready_to_be_refreshed).to be(false)
      end

      context "with a locked field" do
        let(:params) { {billing_anchor_date: "2026-03-01", tax_codes: [tax.code]} }

        it "rejects the edit and keeps the taxes" do
          expect(result.error.messages[:contract]).to eq(["contract_locked"])
          expect(contract.reload.taxes).to eq([old_tax])
        end
      end
    end

    context "when the contract is a draft" do
      let(:contract) { create(:contract, :draft, organization:, customer:, catalog_plan:) }

      it "replaces the contract's taxes" do
        expect(result).to be_success
        expect(contract.reload.taxes).to eq([tax])
      end
    end

    %i[terminated canceled].each do |status|
      context "when the contract is #{status}" do
        let(:contract) { create(:contract, status, organization:, customer:, catalog_plan:) }

        it "rejects the edit and keeps the taxes" do
          expect(result.error.messages[:contract]).to eq(["contract_locked"])
          expect(contract.reload.taxes).to eq([old_tax])
        end
      end
    end
  end

  context "with connections" do
    let(:organization) { create(:organization, feature_flags: %w[product_catalog multi_connection]) }
    let(:contract) { create(:contract, organization:, customer:, catalog_plan:) }
    let(:default_connection) { create(:stripe_customer, customer:, code: "stripe_default", is_default: true) }
    let(:pinned_connection) { create(:gocardless_customer, customer:, code: "gocardless_eu") }
    let(:params) { {connections: {payment: {code: "gocardless_eu"}}} }

    before do
      default_connection
      pinned_connection
    end

    it "pins the connection on an active contract, as an administrative field" do
      expect(result).to be_success
      expect(contract.reload.billing_object_connections.sole).to have_attributes(
        category: "payment",
        behavior: "specific",
        payment_provider_customer_id: pinned_connection.id
      )
    end

    context "when the category goes back to inherit" do
      let(:params) { {connections: {payment: {behavior: "inherit"}}} }

      before do
        create(:billing_object_connection, owner: contract, category: "payment", behavior: "specific", payment_provider_customer: pinned_connection)
      end

      it "removes the override" do
        expect(result).to be_success
        expect(contract.reload.billing_object_connections).to be_empty
      end
    end

    context "when the code matches no connection of the customer" do
      let(:params) { {name: "Renamed", connections: {payment: {code: "unknown"}}} }

      it "fails with connection_not_found and changes nothing" do
        expect(result.error.messages[:connections]).to eq(["connection_not_found"])
        expect(contract.reload.name).not_to eq("Renamed")
        expect(contract.billing_object_connections).to be_empty
      end
    end

    context "when the multi_connection flag is disabled" do
      let(:organization) { create(:organization, feature_flags: ["product_catalog"]) }

      it "refuses the edit" do
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(contract.reload.billing_object_connections).to be_empty
      end
    end
  end

  context "when skipping invoice custom sections" do
    let(:params) { {invoice_custom_section: {skip_invoice_custom_sections: true}} }

    before { create(:contract_applied_invoice_custom_section, organization:, contract:) }

    it "flags the contract and removes the attached sections" do
      expect(result).to be_success
      expect(contract.reload.skip_invoice_custom_sections).to be(true)
      expect(contract.applied_invoice_custom_sections).to be_empty
    end
  end

  context "when changing the plan" do
    let(:new_rate_card) { create(:rate_card, organization:) }
    let(:other_plan) { create(:catalog_plan, organization:) }
    let(:params) { {plan_code: other_plan.code} }
    let(:old_card) { create(:contract_rate_card, organization:, contract:, rate_card: create(:rate_card, organization:)) }
    let(:old_phase) { create(:rate_phase, :contract_level, organization:, contract_rate_card: old_card) }

    let(:new_plan_rate_card) { create(:plan_rate_card, organization:, catalog_plan: other_plan, rate_card: new_rate_card, units: 3) }

    before do
      old_phase
      create(:rate_phase, organization:, plan_rate_card: new_plan_rate_card, code: "intro", position: 1)
    end

    it "re-materializes the rate cards from the new plan with their phases" do
      expect(result).to be_success
      expect(contract.reload.catalog_plan).to eq(other_plan)
      card = contract.applied_rate_cards.sole
      expect(card.rate_card).to eq(new_rate_card)
      expect(card.terms.sole.units).to eq(3)
      expect(card.rate_phases.map(&:code)).to eq(["intro"])
    end

    context "when the customer moved timezone since the replaced card was captured" do
      let(:customer) { create(:customer, organization:, timezone: "Europe/Paris") }
      let(:old_card) do
        create(:contract_rate_card, organization:, contract:, rate_card: create(:rate_card, organization:), billing_timezone: "UTC")
      end

      it "captures the customer's current timezone on the new cards" do
        expect(result).to be_success
        expect(contract.reload.applied_rate_cards.sole.billing_timezone).to eq("Europe/Paris")
        expect(old_card.reload.billing_timezone).to eq("UTC")
      end
    end

    it "discards the replaced cards along with their phases" do
      result

      expect(old_card.reload).to be_discarded
      expect(old_phase.reload).to be_discarded
    end

    it "publishes one contract.updated pair with the old and new card hierarchy" do
      old_card
      old_phase
      new_plan_rate_card
      expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).exactly(1).times

      expect(SendWebhookJob).to have_been_enqueued.with("contract.updated", contract)
      expect(Utils::ActivityLog).to have_produced("contract.updated").with(contract).after_commit
      expect(Utils::ActivityLog).not_to have_produced("contract_rate_card.deleted")
      expect(Utils::ActivityLog).not_to have_produced("contract_rate_card.created")
    end

    context "when the existing start has already arrived" do
      let(:started_at) { Time.utc(2026, 9, 1, 14, 30) }
      let(:contract) { create(:contract, :pending, organization:, customer:, catalog_plan:, started_at:) }

      around { |example| travel_to(Time.utc(2026, 9, 30, 12)) { example.run } }

      before { create(:rate_card_rate, organization:, rate_card: new_rate_card, effective_from: Time.utc(2026, 8, 1)) }

      it "keeps the contract pending but projects the replacement card's first close" do
        expect { result }.not_to change(BillingOperation, :count)
        expect(result).to be_success
        expect(contract.reload).to have_attributes(status: "pending", catalog_plan: other_plan, started_at:)
        expect(old_card.reload).to be_discarded
        expect(contract.applied_rate_cards.sole).to have_attributes(
          rate_card: new_rate_card, next_billing_at: Time.utc(2026, 10, 1)
        )
      end
    end

    context "when the new start has also arrived" do
      let(:started_at) { Time.utc(2026, 9, 1, 14, 30) }
      let(:params) { super().merge(started_at: started_at.iso8601) }
      let(:new_product) { create(:product, :fixed, organization:) }
      let(:new_rate_card) { create(:rate_card, :advance, organization:, product: new_product) }
      let(:new_rate) { create(:rate_card_rate, organization:, rate_card: new_rate_card, effective_from: Time.utc(2026, 8, 1)) }

      around { |example| travel_to(Time.utc(2026, 9, 30, 12)) { example.run } }

      before { new_rate }

      it "activates the replacement card and schedules only its first obligation" do
        expect { result }.to change(BillingOperation, :count).by(1)
        expect(result).to be_success
        expect(contract.reload).to have_attributes(status: "active", catalog_plan: other_plan, started_at:)
        expect(old_card.reload).to be_discarded
        expect(old_phase.reload).to be_discarded

        cycle_start = Time.utc(2026, 9, 1)
        cycle_end = Time.utc(2026, 10, 1)
        card = contract.applied_rate_cards.sole
        expect(card).to have_attributes(rate_card: new_rate_card, next_billing_at: cycle_start)
        operation = card.billing_operations.sole
        expect(operation).to have_attributes(
          action_type: "renew_fixed_advance", reason: "contract_activation", billing_at: cycle_start,
          target_cycle_started_at: cycle_start, coverage_started_at: cycle_start, coverage_ended_at: cycle_end
        )
        expect(operation.segments.sole).to have_attributes(rate_card_rate: new_rate, started_at: cycle_start, ended_at: cycle_end)
      end
    end

    context "when the contract has a wallet from its previous plan" do
      let(:old_wallet) { create(:catalog_wallet, organization:, contract:, customer:, code: "ai_credits") }
      let(:old_allocation) { create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: old_wallet) }
      let(:plan_wallet) { create(:plan_wallet, organization:, catalog_plan: other_plan, code: "ai_credits") }

      before do
        old_allocation
        create(:plan_wallet_credit_allocation, organization:, plan_wallet:, code: "monthly_allowance")
      end

      it "discards the wallet along with its rules" do
        expect(result).to be_success

        expect(old_wallet.reload).to be_discarded
        expect(old_allocation.reload).to be_discarded
        expect(old_allocation.updated_at).to eq(old_allocation.deleted_at)
      end

      it "gives the contract no wallet from the new plan" do
        expect(result).to be_success

        expect(contract.reload.wallets).to be_empty
      end

      context "when the contract has a second wallet" do
        let(:second_wallet) { create(:catalog_wallet, organization:, contract:, customer:, code: "support_credits") }

        before { second_wallet }

        it "discards each of them" do
          expect(result).to be_success

          expect([old_wallet, second_wallet].map(&:reload)).to all(be_discarded)
        end
      end

      context "when another contract of the customer has a wallet" do
        let(:other_wallet) { create(:catalog_wallet, organization:, customer:, code: "ai_credits") }

        before { other_wallet }

        it "keeps that wallet" do
          expect(result).to be_success

          expect(other_wallet.reload).not_to be_discarded
        end
      end

      context "when the organization has contract wallets enabled" do
        let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }

        it "gives the contract the new plan's wallet only" do
          expect(result).to be_success

          wallet = contract.reload.wallets.sole
          expect(wallet).not_to eq(old_wallet)
          expect(wallet).to have_attributes(code: "ai_credits", customer:)
          expect(wallet.credit_allocations.sole.code).to eq("monthly_allowance")
          perform_enqueued_jobs(only: SendWebhookJob)
          expect(organization.webhooks.where(webhook_type: "contract_wallet.created").sole.object_id).to eq(wallet.id)
        end

        context "when an old credit allocation names an old card's slice" do
          let(:old_allocation) do
            create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: old_wallet, product: old_card.rate_card.product)
          end

          it "discards the old wallet before replacing the cards" do
            expect(result).to be_success

            expect(old_allocation.reload).to be_discarded
            expect(old_wallet.reload).to be_discarded
            expect(old_card.reload).to be_discarded
            expect(old_wallet.deleted_at).to be < old_card.deleted_at
            expect(contract.reload.applied_rate_cards.sole.rate_card).to eq(new_rate_card)
            wallet = contract.wallets.sole
            expect(wallet).not_to eq(old_wallet)
            expect(wallet.credit_allocations.sole.code).to eq("monthly_allowance")
          end

          it "looks for no credit allocation on each old card" do
            statements = capture_sql { result }

            expect(result).to be_success
            expect(statements).not_to include(a_string_matching(/SELECT 1 AS one FROM "catalog_wallet_credit_allocations".*"product_id" =/))
          end
        end
      end

      context "when the wallets have alerts" do
        let(:old_alert) { create(:catalog_wallet_alert, organization:, catalog_wallet: old_wallet, code: "low_balance", name: "Edited on the contract") }
        let(:old_threshold) { create(:catalog_wallet_alert_threshold, organization:, catalog_wallet_alert: old_alert, value: 100) }
        let(:alert_template) { create(:plan_wallet_alert, organization:, plan_wallet:, code: "low_balance", name: "Low balance") }

        before do
          old_threshold
          create(:catalog_wallet_alert_threshold, :template, organization:, plan_wallet_alert: alert_template, value: 2_000)
        end

        it "deletes the alerts of the discarded wallet, thresholds included" do
          expect(result).to be_success

          expect(UsageMonitoring::CatalogWalletAlert.where(id: old_alert.id)).to be_empty
          expect(UsageMonitoring::CatalogWalletAlertThreshold.where(id: old_threshold.id)).to be_empty
        end

        context "when another contract of the customer has a wallet with alerts" do
          let(:other_wallet) { create(:catalog_wallet, organization:, customer:, code: "ai_credits") }
          let(:other_alert) { create(:catalog_wallet_alert, organization:, catalog_wallet: other_wallet, code: "low_balance") }
          let(:other_threshold) { create(:catalog_wallet_alert_threshold, organization:, catalog_wallet_alert: other_alert, value: 100) }

          before { other_threshold }

          it "keeps that wallet's alerts" do
            expect(result).to be_success

            expect(other_alert.reload.thresholds).to eq([other_threshold])
          end
        end

        context "when the organization has contract wallets enabled" do
          let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }

          it "gives the new wallet the new plan's alerts, not the edits made on the old one" do
            expect(result).to be_success

            alert = contract.reload.wallets.sole.alerts.sole
            expect(alert).to have_attributes(code: "low_balance", name: "Low balance")
            expect(alert.thresholds.pluck(:value)).to eq([2_000])
          end
        end
      end
    end

    context "when the plan is removed" do
      let(:params) { {plan_code: nil} }
      let(:wallet) { create(:catalog_wallet, organization:, contract:, customer:) }

      before { wallet }

      it "discards the contract's wallets" do
        expect(result).to be_success

        expect(contract.reload.catalog_plan).to be_nil
        expect(wallet.reload).to be_discarded
      end
    end
  end

  context "when moving the start of a pending contract" do
    let(:contract) { create(:contract, :pending, organization:, customer:, catalog_plan:, started_at: Time.zone.parse("2026-10-15")) }
    let(:activation_product) { create(:product, :fixed, organization:) }
    let(:activation_rate_card) { create(:rate_card, organization:, product: activation_product, billing_timing: "advance") }
    let(:billing_timezone) { nil }
    let(:inherited_card) do
      create(
        :contract_rate_card,
        organization:,
        contract:,
        rate_card: activation_rate_card,
        billing_timezone:,
        effective_date: Date.new(2026, 10, 15),
        billing_anchor_date: Date.new(2026, 10, 15)
      )
    end
    let(:anchored_card) do
      create(
        :contract_rate_card,
        organization:,
        contract:,
        billing_timezone:,
        effective_date: Date.new(2026, 10, 15),
        billing_anchor_date: Date.new(2026, 10, 1)
      )
    end
    let(:params) { {started_at: "2026-11-01T00:00:00"} }

    around { |example| travel_to(Time.zone.parse("2026-09-30T12:00:00Z")) { example.run } }

    before do
      inherited_card
      anchored_card
      create(:rate_card_rate, organization:, rate_card: activation_rate_card, effective_from: Time.zone.parse("2026-09-01"), billing_interval_count: 1, billing_interval_unit: "month")
    end

    it "starts its cards on the new date, keeping an anchor set on a card" do
      expect(result).to be_success
      expect(contract.reload).to be_pending
      expect(inherited_card.reload).to have_attributes(
        effective_date: Date.new(2026, 11, 1),
        billing_anchor_date: Date.new(2026, 11, 1)
      )
      expect(anchored_card.reload).to have_attributes(effective_date: Date.new(2026, 11, 1), billing_anchor_date: Date.new(2026, 10, 1))
    end

    context "when moving the start after the customer changed timezone" do
      let(:customer) { create(:customer, organization:, timezone: "America/New_York") }
      let(:billing_timezone) { "America/New_York" }
      let(:status) { :pending }
      let(:ended_at) { nil }
      let(:contract) do
        create(:contract, status, organization:, customer:, catalog_plan:, started_at: Time.utc(2026, 10, 15, 4), ended_at:)
      end
      let(:activation_rate_card) { create(:rate_card, :advance, organization:, product: activation_product, proration: true) }
      let(:params) { {started_at: "2027-01-10"} }
      let(:first_billing_at) { Time.utc(2027, 1, 10, 5) }

      before { customer.update!(timezone: "Europe/Paris") }

      it "opens coverage on the next New York day without moving the card anchors to that day" do
        expect(result).to be_success
        expect(contract.reload).to have_attributes(status: "pending", started_at: Time.utc(2027, 1, 9, 23))
        expect(inherited_card.reload).to have_attributes(
          billing_timezone: "America/New_York",
          effective_date: Date.new(2027, 1, 10),
          billing_anchor_date: Date.new(2027, 1, 9),
          next_billing_at: first_billing_at
        )
        expect(anchored_card.reload).to have_attributes(
          effective_date: Date.new(2027, 1, 10), billing_anchor_date: Date.new(2026, 10, 1)
        )
      end

      it "starts advance billing at the saved coverage date even after another timezone change" do
        expect(result).to be_success
        customer.update!(timezone: "UTC")

        Contracts::ActivateService.call!(contract:, timestamp: first_billing_at)

        expect(contract.reload).to be_active
        expect(inherited_card.reload).to have_attributes(
          effective_date: Date.new(2027, 1, 10), billing_anchor_date: Date.new(2027, 1, 9), next_billing_at: first_billing_at
        )
        operation = inherited_card.billing_operations.sole
        expect(operation).to have_attributes(
          action_type: "renew_fixed_advance", reason: "contract_activation",
          billing_at: first_billing_at, coverage_started_at: first_billing_at, coverage_ended_at: Time.utc(2027, 2, 9, 5)
        )
        # Jan 10 to Feb 9 covers 30 of the 31 days in the Jan 9 to Feb 9 interval.
        expect(operation.segments.sole.proration_ratio).to eq((BigDecimal("30") / 31).round(10))
      end

      it "moves the inherited anchor on a second start edit even though it differs from the effective date" do
        expect(result).to be_success

        described_class.call!(contract:, params: {started_at: "2027-01-18"})

        expect(inherited_card.reload).to have_attributes(
          effective_date: Date.new(2027, 1, 18), billing_anchor_date: Date.new(2027, 1, 17)
        )
        expect(anchored_card.reload.billing_anchor_date).to eq(Date.new(2026, 10, 1))
      end

      it "applies a new contract anchor without changing the rounded effective date" do
        expect(result).to be_success

        described_class.call!(contract:, params: {billing_anchor_date: "2027-01-05"})

        expect(inherited_card.reload).to have_attributes(
          effective_date: Date.new(2027, 1, 10), billing_anchor_date: Date.new(2027, 1, 5)
        )
      end

      context "when the new start is at midday on the same calendar date in both timezones" do
        let(:params) { {started_at: "2027-01-10T12:00:00+01:00"} }

        it "still starts billing at the card's local midnight that day" do
          expect(result).to be_success
          expect(contract.reload.started_at).to eq(Time.utc(2027, 1, 10, 11))
          expect(inherited_card.reload).to have_attributes(
            effective_date: Date.new(2027, 1, 10), billing_anchor_date: Date.new(2027, 1, 10), next_billing_at: first_billing_at
          )
        end
      end

      context "when the contract is a draft" do
        let(:status) { :draft }

        it "rounds up the effective date without starting the contract" do
          expect(result).to be_success
          expect(contract.reload).to be_draft
          expect(inherited_card.reload).to have_attributes(
            effective_date: Date.new(2027, 1, 10), billing_anchor_date: Date.new(2027, 1, 9), next_billing_at: first_billing_at
          )
        end
      end

      context "when the contract ends before the next New York midnight" do
        let(:ended_at) { Time.utc(2027, 1, 10, 2) }

        it "accepts the edit but finds no coverage to bill at activation" do
          expect(result).to be_success
          expect(contract.reload.started_at).to eq(Time.utc(2027, 1, 9, 23))

          Contracts::ActivateService.call!(contract:, timestamp: Time.utc(2027, 1, 10))

          expect(contract.reload).to be_active
          expect(inherited_card.reload).to have_attributes(effective_date: Date.new(2027, 1, 10), next_billing_at: nil)
          expect(inherited_card.billing_operations).to be_empty
        end
      end
    end

    context "with a card starting on its own date" do
      let(:dated_card) do
        create(:contract_rate_card, organization:, contract:, billing_timezone: "UTC", effective_date: Date.new(2026, 10, 25), billing_anchor_date: Date.new(2026, 10, 15))
      end

      before { dated_card }

      context "when the start moves earlier" do
        let(:params) { {started_at: "2026-10-01T00:00:00"} }

        it "keeps the card's date and moves the anchor it inherited, as the cards on the old start do" do
          expect(result).to be_success
          expect(dated_card.reload).to have_attributes(effective_date: Date.new(2026, 10, 25), billing_anchor_date: Date.new(2026, 10, 1))
          expect(inherited_card.reload).to have_attributes(effective_date: Date.new(2026, 10, 1), billing_anchor_date: Date.new(2026, 10, 1))
        end
      end

      context "when the start moves later, before the card's date" do
        let(:params) { {started_at: "2026-10-20T00:00:00"} }

        it "keeps the card's date and moves its inherited anchor" do
          result

          expect(dated_card.reload).to have_attributes(effective_date: Date.new(2026, 10, 25), billing_anchor_date: Date.new(2026, 10, 20))
        end
      end

      context "when the start moves past the card's date" do
        it "starts the card on the new start, anchored on it" do
          result

          expect(dated_card.reload).to have_attributes(effective_date: Date.new(2026, 11, 1), billing_anchor_date: Date.new(2026, 11, 1))
        end
      end

      context "when an anchor is set on the contract" do
        let(:params) { {billing_anchor_date: "2026-10-20"} }

        it "moves the card's inherited anchor to it" do
          result

          expect(dated_card.reload).to have_attributes(effective_date: Date.new(2026, 10, 25), billing_anchor_date: Date.new(2026, 10, 20))
        end
      end

      context "when the card's own anchor is its start date" do
        let(:dated_card) do
          create(:contract_rate_card, organization:, contract:, billing_timezone: "UTC", effective_date: Date.new(2026, 10, 25), billing_anchor_date: Date.new(2026, 10, 25))
        end
        let(:params) { {started_at: "2026-10-01T00:00:00"} }

        it "keeps it" do
          result

          expect(dated_card.reload).to have_attributes(effective_date: Date.new(2026, 10, 25), billing_anchor_date: Date.new(2026, 10, 25))
        end
      end

      context "when the card has an anchor of its own" do
        let(:dated_card) do
          create(:contract_rate_card, organization:, contract:, billing_timezone: "UTC", effective_date: Date.new(2026, 10, 25), billing_anchor_date: Date.new(2026, 10, 5))
        end
        let(:params) { {started_at: "2026-10-01T00:00:00"} }

        it "keeps it" do
          result

          expect(dated_card.reload).to have_attributes(effective_date: Date.new(2026, 10, 25), billing_anchor_date: Date.new(2026, 10, 5))
        end
      end
    end

    context "with a card left on a start date moved before cards followed it" do
      let(:contract) { create(:contract, :pending, organization:, customer:, catalog_plan:, started_at: Time.zone.parse("2026-10-20")) }
      let(:stale_card) do
        create(
          :contract_rate_card,
          organization:,
          contract:,
          effective_date: Date.new(2026, 10, 15),
          billing_anchor_date: Date.new(2026, 10, 15)
        )
      end
      let(:params) { {started_at: "2026-11-01T00:00:00"} }

      before { stale_card }

      it "treats its anchor on the old start day as inherited" do
        result

        expect(stale_card.reload).to have_attributes(effective_date: Date.new(2026, 11, 1), billing_anchor_date: Date.new(2026, 11, 1))
      end
    end

    context "with an anchor set on a card to the start day of a contract with its own anchor" do
      let(:contract) do
        create(:contract, :pending, organization:, customer:, catalog_plan:, started_at: Time.zone.parse("2026-10-15"), billing_anchor_date: Date.new(2026, 10, 1))
      end
      let(:own_anchor_card) do
        create(
          :contract_rate_card,
          organization:,
          contract:,
          effective_date: Date.new(2026, 10, 15),
          billing_anchor_date: Date.new(2026, 10, 15)
        )
      end

      before { own_anchor_card }

      it "keeps the card's anchor" do
        result

        expect(own_anchor_card.reload).to have_attributes(effective_date: Date.new(2026, 11, 1), billing_anchor_date: Date.new(2026, 10, 15))
      end
    end

    context "when the anchor moves along with the invoice section settings" do
      let(:params) { {billing_anchor_date: "2026-10-20", invoice_custom_section: {skip_invoice_custom_sections: true}} }

      it "still moves the inherited card anchors" do
        result

        expect(inherited_card.reload.billing_anchor_date).to eq(Date.new(2026, 10, 20))
      end
    end

    context "when only the anchor moves" do
      let(:params) { {billing_anchor_date: "2026-10-20"} }

      it "moves the inherited card anchors only" do
        expect(result).to be_success
        expect(inherited_card.reload.billing_anchor_date).to eq(Date.new(2026, 10, 20))
        expect(anchored_card.reload.billing_anchor_date).to eq(Date.new(2026, 10, 1))
      end
    end

    context "when the clock activated the contract since it was loaded" do
      before { Contract.where(id: contract.id).update_all(status: :active) } # rubocop:disable Rails/SkipsModelValidations

      it "applies the active rules and leaves the start in place" do
        expect(result.error.messages[:contract]).to eq(["contract_locked"])
        expect(contract.reload.started_at).to eq(Time.zone.parse("2026-10-15"))
        expect(inherited_card.reload.effective_date).to eq(Date.new(2026, 10, 15))
      end
    end

    context "when the new start arrives during reseeding" do
      let(:started_at) { Time.utc(2026, 10, 1) }
      let(:params) { {started_at: started_at.iso8601} }

      before do
        allow(ContractRateCards::SeedLifecycleService).to receive(:call!).and_wrap_original do |original, **attributes|
          seeded = original.call(**attributes)
          travel_to(started_at)
          seeded
        end
      end

      it "still activates and schedules the now-due operation" do
        expect { result }.to change(BillingOperation, :count).by(1)
        expect(result).to be_success
        expect(contract.reload).to be_active
        expect(inherited_card.reload.next_billing_at).to eq(started_at)
        expect(inherited_card.billing_operations.sole).to have_attributes(
          action_type: "renew_fixed_advance", reason: "contract_activation", billing_at: started_at, target_cycle_started_at: started_at
        )
      end
    end

    context "when the new start has arrived" do
      let(:params) { {started_at: "2026-09-29T00:00:00"} }

      it "activates the contract and schedules its billing" do
        expect(result).to be_success
        expect(contract.reload).to be_active
        expect(inherited_card.reload.effective_date).to eq(Date.new(2026, 9, 29))
        expect(BillingOperations::ScheduleJob).to have_been_enqueued.with(customer.id)
        expect(inherited_card.reload.next_billing_at).to eq(Time.zone.parse("2026-09-29"))
        expect(inherited_card.billing_operations.sole).to have_attributes(
          action_type: "renew_fixed_advance", reason: "contract_activation",
          billing_at: Time.zone.parse("2026-09-29"), target_cycle_started_at: Time.zone.parse("2026-09-29")
        )
      end

      context "when the contract is not eligible to activate" do
        let(:activation_rate_card) { create(:rate_card, organization:, product: activation_product, billing_timing: "arrears") }

        before { allow(contract).to receive(:activation_due?).and_return(false) }

        it "re-seeds the clock without activating the contract" do
          expect { result }.not_to change(BillingOperation, :count)
          expect(result).to be_success
          expect(contract.reload).to be_pending
          expect(inherited_card.reload).to have_attributes(
            effective_date: Date.new(2026, 9, 29),
            next_billing_at: Time.utc(2026, 10, 29)
          )
        end
      end

      context "when cursor persistence fails" do
        let(:failure_product) { create(:product, :fixed, organization:) }
        let(:failure_rate_card) { create(:rate_card, organization:, product: failure_product, billing_timing: "advance") }
        let(:failure_card) do
          create(
            :contract_rate_card, organization:, contract:,
            rate_card: failure_rate_card,
            effective_date: Date.new(2026, 9, 29), billing_anchor_date: Date.new(2026, 9, 29)
          )
        end
        let(:operation_writes) { [] }

        before do
          failure_card
          create(:rate_card_rate, organization:, rate_card: failure_card.rate_card, effective_from: Time.zone.parse("2026-09-01"), billing_interval_count: 1, billing_interval_unit: "month")
          allow(ContractRateCards::ResetBillingClockService).to receive(:call!).and_wrap_original do |original, **attributes|
            operation_writes << attributes
            raise ActiveRecord::RecordInvalid.new(failure_card) if operation_writes.size == 2

            original.call(**attributes)
          end
        end

        it "rolls back the moved start, activation and earlier cursors" do
          expect { result }.not_to change { inherited_card.reload.next_billing_at }
          expect(result).not_to be_success
          expect(contract.reload).to have_attributes(status: "pending", started_at: Time.zone.parse("2026-10-15"))
          expect(BillingOperation.where(contract_rate_card_id: [inherited_card.id, failure_card.id])).to be_empty
        end
      end

      it "publishes contract.updated and exactly one contract.started pair" do
        expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).exactly(2).times

        expect(SendWebhookJob).to have_been_enqueued.with("contract.updated", contract)
        expect(SendWebhookJob).to have_been_enqueued.with("contract.started", contract)
        expect(Utils::ActivityLog).to have_produced("contract.updated").with(contract).after_commit
        expect(Utils::ActivityLog).to have_produced("contract.started").with(contract).after_commit
      end

      context "when an active contract shares its external id" do
        before { create(:contract, organization:, customer:, external_id: contract.external_id) }

        it "fails and keeps the previous start" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)
          expect(result.error.messages[:external_id]).to eq(["active_contract_exists"])
          expect(contract.reload).to have_attributes(status: "pending", started_at: Time.zone.parse("2026-10-15"))
          expect(inherited_card.reload.effective_date).to eq(Date.new(2026, 10, 15))
          expect(Utils::ActivityLog).not_to have_produced("contract.updated")
          expect(Utils::ActivityLog).not_to have_produced("contract.started").after_commit
        end
      end
    end
  end

  context "when moving the start of a plan-less pending contract to a passed date" do
    let(:catalog_plan) { nil }
    let(:contract) { create(:contract, :pending, organization:, customer:, catalog_plan:, started_at: Time.zone.parse("2026-10-15")) }
    let(:params) { {started_at: "2026-09-29T00:00:00"} }

    around { |example| travel_to(Time.zone.parse("2026-09-30T12:00:00Z")) { example.run } }

    it "refuses to activate it without any rate card" do
      expect { result }.not_to have_enqueued_job(SendWebhookJob)
      expect(result.error.messages).to eq(applied_rate_cards: ["value_is_mandatory"])
      expect(contract.reload).to have_attributes(status: "pending", started_at: Time.zone.parse("2026-10-15"))
    end

    context "with a rate card" do
      before { create(:contract_rate_card, organization:, contract:, effective_date: Date.new(2026, 10, 15)) }

      it "activates it" do
        expect(result).to be_success
        expect(contract.reload).to be_active
      end
    end

    context "with tax codes" do
      let(:tax) { create(:tax, organization:) }
      let(:params) { super().merge(tax_codes: [tax.code]) }

      it "leaves the taxes as they were too" do
        expect(result.error.messages).to eq(applied_rate_cards: ["value_is_mandatory"])
        expect(contract.reload.taxes).to be_empty
      end
    end

    context "when the contract is a draft" do
      let(:contract) { create(:contract, :draft, organization:, customer:, catalog_plan:, started_at: Time.zone.parse("2026-10-15")) }

      it "moves the start and keeps it a draft, which can still get rate cards" do
        expect(result).to be_success
        expect(contract.reload).to have_attributes(status: "draft", started_at: Time.zone.parse("2026-09-29"))
      end
    end

    context "when its start had already passed" do
      let(:contract) { create(:contract, :pending, organization:, customer:, catalog_plan:, started_at: Time.zone.parse("2026-09-15")) }

      it "corrects the start and keeps it pending" do
        expect(result).to be_success
        expect(contract.reload).to have_attributes(status: "pending", started_at: Time.zone.parse("2026-09-29"))
      end
    end

    context "when moving it to another future date" do
      let(:params) { {started_at: "2026-10-20T00:00:00"} }

      it "moves the start and keeps it pending" do
        expect(result).to be_success
        expect(contract.reload).to have_attributes(status: "pending", started_at: Time.zone.parse("2026-10-20"))
      end
    end

    context "when the plan is removed at the same time" do
      let(:catalog_plan) { create(:catalog_plan, organization:) }
      let(:params) { super().merge(plan_code: nil) }

      before { create(:contract_rate_card, organization:, contract:, effective_date: Date.new(2026, 10, 15)) }

      it "refuses it, as removing the plan removes its rate cards" do
        expect(result.error.messages).to eq(applied_rate_cards: ["value_is_mandatory"])
        expect(contract.reload).to have_attributes(catalog_plan:, status: "pending")
        expect(contract.applied_rate_cards.count).to eq(1)
      end
    end
  end

  context "when the contract is a draft" do
    let(:contract) { create(:contract, :draft, organization:, customer:, catalog_plan:, started_at: Time.zone.parse("2026-10-15")) }

    around { |example| travel_to(Time.zone.parse("2026-09-30T12:00:00Z")) { example.run } }

    context "when changing the plan" do
      let(:other_plan) { create(:catalog_plan, organization:) }
      let(:new_rate_card) { create(:rate_card, organization:) }
      let(:old_card) { create(:contract_rate_card, organization:, contract:, rate_card: create(:rate_card, organization:)) }
      let(:params) { {plan_code: other_plan.code} }

      before do
        old_card
        create(:plan_rate_card, organization:, catalog_plan: other_plan, rate_card: new_rate_card)
      end

      it "re-materializes the rate cards from the new plan" do
        expect(result).to be_success
        expect(contract.reload.catalog_plan).to eq(other_plan)
        expect(contract.applied_rate_cards.map(&:rate_card)).to eq([new_rate_card])
        expect(old_card.reload).to be_discarded
      end
    end

    context "when moving the start into the past" do
      let(:params) { {started_at: "2026-09-01T00:00:00"} }

      it "applies the authoring fields and keeps it a draft" do
        expect(result).to be_success
        expect(contract.reload).to have_attributes(
          status: "draft", started_at: Time.zone.parse("2026-09-01")
        )
      end
    end
  end

  context "when renaming a pending contract whose start has passed" do
    let(:contract) { create(:contract, :pending, organization:, customer:, catalog_plan:, started_at: 1.hour.ago) }
    let(:params) { {name: "Renamed"} }

    before { create(:contract, organization:, customer:, external_id: contract.external_id) }

    it "leaves activation to the clock, so the edit goes through next to an active sibling" do
      expect(result).to be_success
      expect(contract.reload).to have_attributes(name: "Renamed", status: "pending")
    end
  end

  context "when resending the current plan code" do
    let(:params) { {name: "Renamed", plan_code: catalog_plan.code} }

    it "accepts the edit" do
      expect(result).to be_success
      expect(contract.reload.name).to eq("Renamed")
    end

    context "when the contract has a wallet" do
      let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
      let(:wallet) { create(:catalog_wallet, organization:, contract:, customer:) }

      before do
        wallet
        create(:plan_wallet, organization:, catalog_plan:)
      end

      it "keeps the contract's wallets as they are" do
        expect(result).to be_success

        expect(contract.reload.wallets).to eq([wallet])
      end
    end
  end

  context "without a plan" do
    let(:catalog_plan) { nil }

    [nil, ""].each do |plan_code|
      context "with #{plan_code.inspect} as the plan code" do
        let(:params) { {name: "Renamed", plan_code:} }

        it "accepts the edit" do
          expect(result).to be_success
          expect(contract.reload.name).to eq("Renamed")
        end
      end
    end
  end

  context "when the new plan is being deleted", transaction: false do
    let(:other_plan) { create(:catalog_plan, organization:) }
    let(:params) { {plan_code: other_plan.code} }
    let(:locked) { Queue.new }
    let(:release) { Queue.new }

    after { release << true }

    def hold_plan_deletion(catalog_plan_id)
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ActiveRecord::Base.transaction do
            CatalogPlans::DestroyService.call!(catalog_plan: CatalogPlan.find(catalog_plan_id))
            locked << true
            release.pop
          end
        end
      end
    end

    before do
      contract
    end

    it "waits for the deletion, then returns a not found plan failure" do
      holder = hold_plan_deletion(other_plan.id)
      locked.pop

      updater = Thread.new { ActiveRecord::Base.connection_pool.with_connection { result } }
      expect(updater.join(0.5)).to be_nil

      release << true
      holder.join
      updater.join
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(result.error.resource).to eq("plan")
      expect(contract.reload.catalog_plan).to eq(catalog_plan)
    end
  end

  context "when a feature copied from the plan is deleted during a plan change", transaction: false do
    let(:contract) { create(:contract, :draft, organization:, customer:, catalog_plan:, sync_from_plan: false) }
    let(:other_plan) { create(:catalog_plan, organization:) }
    let(:feature) { create(:feature, organization:) }
    let(:params) { {plan_code: other_plan.code} }
    let(:locked) { Queue.new }
    let(:release) { Queue.new }

    before do
      create(:entitlement, :contract, organization:, contract:, feature:)
      create(:entitlement, :catalog_plan, organization:, catalog_plan: other_plan, feature:)
    end

    after { release << true }

    # Holds the feature as its deletion does, then deletes it once the plan change waits.
    def hold_feature_deletion(feature_id)
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ActiveRecord::Base.transaction do
            held_feature = Entitlement::Feature.lock.find(feature_id)
            locked << true
            release.pop
            Entitlement::FeatureDestroyService.call!(feature: held_feature)
          end
        end
      end
    end

    it "waits for the deletion without a deadlock, and leaves the feature out" do
      holder = hold_feature_deletion(feature.id)
      locked.pop

      updater = Thread.new { ActiveRecord::Base.connection_pool.with_connection { result } }
      expect(updater.join(0.5)).to be_nil

      release << true
      holder.join
      updater.join
      expect(result).to be_success
      expect(contract.reload.catalog_plan).to eq(other_plan)
      expect(contract.entitlements).to be_empty
    end
  end

  context "when the plan code is unknown" do
    let(:params) { {plan_code: "unknown"} }

    it "returns a not found plan failure" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::NotFoundFailure)
    end
  end

  context "with a malformed date" do
    let(:params) { {started_at: "not-a-date"} }

    it "rejects the value" do
      expect(result).not_to be_success
      expect(result.error.messages[:started_at]).to eq(["value_is_invalid"])
    end
  end

  context "with a boolean date value" do
    let(:contract) { create(:contract, :pending, organization:, customer:, catalog_plan:, ended_at: 1.month.from_now) }
    let(:params) { {ended_at: false} }

    it "rejects it instead of silently clearing the end date" do
      expect(result).not_to be_success
      expect(result.error.messages[:ended_at]).to eq(["value_is_invalid"])
      expect(contract.reload.ended_at).to be_present
    end
  end

  context "when clearing a date with an explicit null" do
    let(:contract) { create(:contract, :pending, organization:, customer:, catalog_plan:, ended_at: 1.month.from_now) }
    let(:params) { {ended_at: nil} }

    it "clears the end date" do
      expect(result).to be_success
      expect(contract.reload.ended_at).to be_nil
    end
  end

  context "when the end date is already in the past" do
    let(:params) { {ended_at: 1.day.ago.iso8601} }

    it "rejects the ended_at" do
      expect(result).not_to be_success
      expect(result.error.messages[:ended_at]).to eq(["already_ended"])
    end
  end

  context "with billing, invoicing and payment settings" do
    let(:billing_entity) { create(:billing_entity, organization:) }
    let(:payment_method) { create(:payment_method, customer:) }
    let(:params) do
      {
        billing_entity_id: billing_entity.id,
        consolidate_invoice: false,
        purchase_order_number: "PO-42",
        payment_method: {payment_method_id: payment_method.id, payment_method_type: "provider"}
      }
    end

    it "updates the settings" do
      expect(result).to be_success
      expect(contract.reload).to have_attributes(
        billing_entity:,
        consolidate_invoice: false,
        purchase_order_number: "PO-42",
        payment_method:,
        payment_method_type: "provider"
      )
    end

    context "when a manual type is paired with a concrete payment method" do
      let(:params) { {payment_method: {payment_method_id: payment_method.id, payment_method_type: "manual"}} }

      it "rejects the contradictory combination" do
        expect(result).not_to be_success
        expect(result.error.messages[:payment_method]).to eq(["invalid_payment_method"])
      end
    end

    context "when the billing entity id is unknown" do
      let(:params) { {billing_entity_id: "00000000-0000-0000-0000-000000000000"} }

      it "returns a not found failure" do
        expect(result).not_to be_success
        expect(result.error.resource).to eq("billing_entity")
      end
    end

    context "when the payment method belongs to another customer" do
      let(:other_payment_method) { create(:payment_method, customer: create(:customer, organization:)) }
      let(:params) { {payment_method: {payment_method_id: other_payment_method.id}} }

      it "returns a not found failure, scoped to the contract's customer" do
        expect(result).not_to be_success
        expect(result.error.resource).to eq("payment_method")
      end
    end

    context "when consolidate_invoice is omitted" do
      let(:contract) { create(:contract, :pending, organization:, customer:, catalog_plan:, consolidate_invoice: false) }
      let(:params) { {name: "Renamed"} }

      it "leaves the stored value unchanged" do
        expect(result).to be_success
        expect(contract.reload.consolidate_invoice).to be(false)
      end
    end

    context "when payment_method_type is omitted" do
      let(:contract) { create(:contract, :pending, organization:, customer:, catalog_plan:, payment_method_type: "manual") }
      let(:params) { {name: "Renamed"} }

      it "leaves the stored payment_method_type unchanged" do
        expect(result).to be_success
        expect(contract.reload.payment_method_type).to eq("manual")
      end
    end

    context "when clearing the override fields with an explicit null" do
      let(:contract) do
        create(:contract, :pending, organization:, customer:, catalog_plan:,
          billing_entity:, purchase_order_number: "PO-1")
      end
      let(:params) { {billing_entity_id: nil, purchase_order_number: nil} }

      it "clears the billing entity override and the purchase order number" do
        expect(result).to be_success
        expect(contract.reload).to have_attributes(billing_entity: nil, purchase_order_number: nil)
      end
    end
  end
end
