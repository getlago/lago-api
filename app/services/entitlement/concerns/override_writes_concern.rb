# frozen_string_literal: true

module Entitlement
  module Concerns
    # The override writes shared by the subscription and the contract core update services. The including service
    # defines `owner_key` (:subscription or :contract), `override_owner`, `feature`, `privilege_params`,
    # `organization` and `save_value!(privilege, &)`.
    module OverrideWritesConcern
      extend ActiveSupport::Concern

      private

      # Restores the plan default of the feature by removing every override and removal of the owner.
      def restore_plan_default(sub_entitlement)
        sub_entitlement&.values&.update_all(discarded_columns) # rubocop:disable Rails/SkipsModelValidations
        sub_entitlement&.discard!
        SubscriptionFeatureRemoval.where(owner_attributes).merge(
          SubscriptionFeatureRemoval.where(feature:)
            .or(SubscriptionFeatureRemoval.where(privilege: feature.privileges))
        ).update_all(discarded_columns) # rubocop:disable Rails/SkipsModelValidations
      end

      def delete_feature_entitlement_removals
        override_owner.entitlement_removals.where(feature:).update_all(discarded_columns) # rubocop:disable Rails/SkipsModelValidations
      end

      def create_entitlement_for_owner
        Entitlement.create!(
          organization: organization,
          feature: feature,
          **owner_attributes
        )
      end

      def create_entitlement_and_values_for_owner
        entitlement = create_entitlement_for_owner

        privilege_params.each do |privilege_code, value|
          privilege = find_privilege!(privilege_code)

          create_entitlement_value(entitlement, privilege, value)
        end

        entitlement
      end

      # With `keep_plan_values: true` (contract REST writes), a value equal to the plan value is stored, not dropped.
      # With `keep_stored_values: true` (contracts), a stored value equal to the sent one is kept, so a value pinned
      # through REST survives a save of the same value that would otherwise drop it as equal to the plan.
      def update_values_for_owner(plan_entitlement, sub_entitlement, keep_plan_values: false, keep_stored_values: false)
        privilege_params.each do |privilege_code, value|
          privilege = find_privilege!(privilege_code)

          plan_val = plan_entitlement&.values&.find { it.privilege.code == privilege_code }
          sub_val = sub_entitlement&.values&.find { it.privilege.code == privilege_code }

          next if keep_stored_values && sub_val && value_is_the_same?(privilege.value_type, value, sub_val.value)

          if !keep_plan_values && plan_val && value_is_the_same?(privilege.value_type, value, plan_val.value)
            sub_val&.discard!
            delete_all_privilege_entitlement_removals(privilege)
          elsif sub_val.nil?
            delete_all_privilege_entitlement_removals(privilege)

            create_entitlement_value(sub_entitlement, privilege, value)
          elsif sub_val && !value_is_the_same?(privilege.value_type, value, sub_val.value)
            save_value!(privilege) { sub_val.update!(value: validate_value(value, privilege)) }
          end
        end
      end

      def value_is_the_same?(type, value1, value2)
        Utils::Entitlement.same_value?(type, value1, value2)
      end

      def delete_all_privilege_entitlement_removals(privilege)
        override_owner.entitlement_removals.where(privilege:).update_all(discarded_columns) # rubocop:disable Rails/SkipsModelValidations
      end

      def create_entitlement_value(entitlement, privilege, value)
        save_value!(privilege) do
          entitlement.values.create!(
            organization: organization,
            privilege: privilege,
            value: validate_value(value, privilege)
          )
        end
      end

      def owner_attributes
        {owner_key => override_owner}
      end

      def find_privilege!(privilege_code)
        feature.privileges.find { it.code == privilege_code } || raise(ActiveRecord::RecordNotFound.new("Entitlement::Privilege"))
      end

      def privilege_params_same_as_plan?(plan_entitlement)
        if privilege_params.keys.sort == plan_entitlement.values.map(&:privilege).map(&:code).sort
          plan_entitlement.values.all? do |v|
            value_is_the_same?(v.privilege.value_type, v.value, privilege_params[v.privilege.code])
          end
        else
          false
        end
      end
    end
  end
end
