# frozen_string_literal: true

module Integrations
  module Aggregator
    module Concerns
      module ReplaceItemsConcern
        extend ActiveSupport::Concern

        private

        # Replaces the integration items of one type. The integration row lock serializes concurrent refreshes,
        # which would otherwise both delete and then collide on the unique index when inserting.
        # Ids are unique per company, so the uniqueness validation adds nothing,
        # and a bulk insert keeps names out of the versions table.
        def replace_items(item_type:, rows:)
          ids = ActiveRecord::Base.transaction do
            integration.lock!
            integration.integration_items.where(item_type:).delete_all
            next [] if rows.empty?

            IntegrationItem.insert_all!(rows, returning: %w[id]).rows.flatten # rubocop:disable Rails/SkipsModelValidations
          end

          IntegrationItem.where(id: ids).in_order_of(:id, ids)
        end
      end
    end
  end
end
