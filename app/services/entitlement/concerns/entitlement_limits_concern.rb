# frozen_string_literal: true

module Entitlement
  module Concerns
    # Limits the entitlements of a catalog plan or a contract, and the values of each feature: legacy plans and
    # subscriptions have no limit.
    module EntitlementLimitsConcern
      extend ActiveSupport::Concern

      MAX_ENTITLEMENTS = 200
      MAX_ENTITLEMENT_VALUES = 50

      private

      # Compares the counts before and after the write, as {entitlements: Integer, values: {feature_code => Integer}}.
      # A count already over its limit before the write is refused only when the write raises it, so that a record
      # over the limit can still be edited.
      def check_entitlement_limits!(before, after, feature_codes)
        errors = {}
        meta = {}

        if after[:entitlements] > MAX_ENTITLEMENTS && after[:entitlements] > before[:entitlements]
          errors[:base] = ["too_many_entitlements"]
          meta[:base] = {max_items: MAX_ENTITLEMENTS}
        end

        # Only the features of the body can gain values.
        feature_codes.each do |feature_code|
          count = after[:values].fetch(feature_code, 0)
          next unless count > MAX_ENTITLEMENT_VALUES && count > before[:values].fetch(feature_code, 0)

          field = :"entitlements.#{feature_code}"
          errors[field] = ["too_many_values"]
          meta[field] = {max_items: MAX_ENTITLEMENT_VALUES}
        end
        result.validation_failure!(errors:, meta:).raise_if_error! if errors.any?
      end
    end
  end
end
