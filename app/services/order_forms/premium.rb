# frozen_string_literal: true

module OrderForms
  module Premium
    extend ActiveSupport::Concern

    # Set form of order_forms_enabled?: keep both rules identical.
    def self.enabled_organizations
      if License.premium?
        Organization.with_feature_flag(:order_forms)
      else
        Organization.none
      end
    end

    private

    def order_forms_enabled?(organization)
      License.premium? && organization.feature_flag_enabled?(:order_forms)
    end
  end
end
