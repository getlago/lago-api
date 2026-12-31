# frozen_string_literal: true

# Stores the currency each contract bills in today: the plan's, else the one of its latest rate card or wallet, as the
# customer's may have changed since, else what Contract#currency read until now: the customer's, or the organization's
# default, which is the one of its oldest active billing entity.
class BackfillContractsCurrency < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    Contract.unscoped.where(currency: nil).in_batches do |contracts|
      # Clients already read this value, so updated_at stays.
      contracts.update_all(<<~SQL) # rubocop:disable Rails/SkipsModelValidations, Lago/UpdateAllUpdatedAt
        currency = COALESCE(
          (SELECT catalog_plans.currency FROM catalog_plans WHERE catalog_plans.id = contracts.catalog_plan_id),
          (
            SELECT rate_cards.currency
            FROM contract_rate_cards
            JOIN rate_cards ON rate_cards.id = contract_rate_cards.rate_card_id
            WHERE contract_rate_cards.contract_id = contracts.id AND contract_rate_cards.deleted_at IS NULL
            ORDER BY contract_rate_cards.created_at DESC, contract_rate_cards.id DESC
            LIMIT 1
          ),
          (
            SELECT catalog_wallets.currency
            FROM catalog_wallets
            WHERE catalog_wallets.contract_id = contracts.id AND catalog_wallets.deleted_at IS NULL
            ORDER BY catalog_wallets.created_at DESC, catalog_wallets.id DESC
            LIMIT 1
          ),
          (SELECT customers.currency FROM customers WHERE customers.id = contracts.customer_id),
          (
            SELECT billing_entities.default_currency
            FROM billing_entities
            WHERE billing_entities.organization_id = contracts.organization_id
              AND billing_entities.archived_at IS NULL
              AND billing_entities.deleted_at IS NULL
            ORDER BY billing_entities.created_at
            LIMIT 1
          ),
          (SELECT organizations.default_currency FROM organizations WHERE organizations.id = contracts.organization_id)
        )
      SQL
    end
  end

  def down
    # The column goes with the previous migration.
  end
end
