# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261222161258_backfill_contracts_currency")

RSpec.describe BackfillContractsCurrency do
  subject(:migrate) { ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:up) } }

  let(:organization) { create(:organization, default_currency: "CHF", billing_entities: [default_entity, archived_entity]) }
  let(:default_entity) { build(:billing_entity, organization: nil, default_currency: "GBP", created_at: 2.days.ago) }
  let(:archived_entity) { build(:billing_entity, organization: nil, default_currency: "JPY", created_at: 3.days.ago, archived_at: 1.day.ago) }
  let(:customer) { create(:customer, organization:, billing_entity: default_entity, currency: "EUR") }
  let(:customer_without_currency) { create(:customer, organization:, billing_entity: other_entity, currency: nil) }
  let(:other_entity) { create(:billing_entity, organization:, default_currency: "CAD") }
  let(:catalog_plan) { create(:catalog_plan, organization:, currency: "USD") }

  # As the previous version wrote them.
  def create_legacy(**attributes)
    create(:contract, organization:, **attributes).tap { it.update_columns(currency: nil, updated_at: Time.utc(2026, 1, 1)) } # rubocop:disable Rails/SkipsModelValidations
  end

  it "stores the currency each contract reads today, whatever its status, without dating it" do
    contracts = Contract::STATUSES.keys.flat_map do |status|
      [create_legacy(customer:, catalog_plan:, status:), create_legacy(customer:, status:)]
    end
    contracts << create_legacy(customer: customer_without_currency)
    read_before = contracts.map { Contract.find(it.id).currency }

    migrate

    stored = contracts.map { it.reload.read_attribute(:currency) }
    # The organization's default is the one of its oldest active billing entity, not of the customer's.
    expect(stored).to eq((%w[USD EUR] * Contract::STATUSES.size) + ["GBP"])
    expect(stored).to eq(read_before)
    expect(contracts.map(&:updated_at)).to all(eq(Time.utc(2026, 1, 1)))
  end

  context "when the customer's currency changed since the contract got rate cards or wallets" do
    let(:contract) { create_legacy(customer:) }

    def attach_card(currency, **attributes)
      create(:contract_rate_card, organization:, contract:, rate_card: create(:rate_card, organization:, currency:), **attributes)
    end

    it "stores the currency of the latest kept card, which the contract is invoiced in" do
      attach_card("USD", created_at: 3.days.ago)
      attach_card("GBP", created_at: 2.days.ago)
      attach_card("JPY", created_at: 1.day.ago).discard!

      migrate

      expect(contract.reload.read_attribute(:currency)).to eq("GBP")
    end

    it "stores the currency of its wallet without a rate card" do
      contract.update_columns(currency: "USD") # rubocop:disable Rails/SkipsModelValidations
      create(:catalog_wallet, organization:, contract:, customer:, currency: "USD")
      contract.update_columns(currency: nil) # rubocop:disable Rails/SkipsModelValidations

      migrate

      expect(contract.reload.read_attribute(:currency)).to eq("USD")
    end
  end

  it "reads a deleted plan and a deleted customer" do
    on_deleted_plan = create_legacy(customer:, catalog_plan:, status: :terminated)
    of_deleted_customer = create_legacy(customer:, status: :terminated)
    catalog_plan.discard!
    customer.discard!

    migrate

    expect(on_deleted_plan.reload.read_attribute(:currency)).to eq("USD")
    expect(of_deleted_customer.reload.read_attribute(:currency)).to eq("EUR")
  end

  it "uses the organization's own default without an active billing entity" do
    contract = create_legacy(customer: customer_without_currency)
    BillingEntity.where(organization:).update_all(archived_at: Time.current, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations

    migrate

    expect(contract.reload.read_attribute(:currency)).to eq("CHF")
  end

  it "keeps the currency a contract already stores, and can run again" do
    contract = create(:contract, organization:, customer:, currency: "JPY")

    2.times { ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:up) } }

    expect(contract.reload.read_attribute(:currency)).to eq("JPY")
  end
end
