# frozen_string_literal: true

module Types
  module Admin
    class ActionEnum < Types::BaseEnum
      graphql_name "AdminActionEnum"

      value "toggle_on", "Feature was enabled"
      value "toggle_off", "Feature was disabled"
      value "org_created", "Feature set during org creation"
      value "rollback", "Change was rolled back"
      value "sandbox_linked", "Organization was linked as a sandbox"
      value "deletion_requested", "Organization deletion was requested"
      value "deletion_retried", "Failed organization deletion was retried"
      value "org_deactivated", "Organization was deactivated"
      value "org_reactivated", "Organization was reactivated"
    end
  end
end
