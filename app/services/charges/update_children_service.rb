# frozen_string_literal: true

module Charges
  class UpdateChildrenService < BaseService
    Result = BaseResult[:charge]

    def initialize(charge:, params:, old_parent_attrs:, old_parent_applied_pricing_unit_attrs:, child_ids:)
      @charge = charge
      @params = params
      @old_parent = Charge.new(old_parent_attrs)
      @child_ids = child_ids

      if old_parent_applied_pricing_unit_attrs.present?
        @old_parent.build_applied_pricing_unit(old_parent_applied_pricing_unit_attrs)
      end

      super
    end

    def call
      return result unless charge

      # skip touching to avoid deadlocks and redundant cascading updates
      Charge.no_touching do
        Plan.no_touching do
          charge.children.where(id: child_ids).find_each do |child_charge|
            update_child(child_charge)
          end
        end
      end

      result.charge = charge
      result
    end

    private

    attr_reader :charge, :params, :old_parent, :child_ids

    # Batches of one cascade hold disjoint children, so they never wait for each other. The row lock re-reads the
    # child: another cascade or a subscription override may have changed it since the batch was loaded.
    def update_child(child_charge)
      child_charge.with_lock("FOR NO KEY UPDATE") do
        Charges::UpdateService.call!(
          charge: child_charge,
          params:,
          cascade_options: {
            cascade: true,
            equal_properties: old_parent.equal_properties?(child_charge),
            equal_applied_pricing_unit_rate: old_parent.equal_applied_pricing_unit_rate?(child_charge)
          }
        )
      end
    end
  end
end
