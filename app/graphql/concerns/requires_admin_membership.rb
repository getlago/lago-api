# frozen_string_literal: true

# Refuses members without the admin role, whatever permissions their custom roles grant.
module RequiresAdminMembership
  extend ActiveSupport::Concern

  private

  def ready?(**args)
    # Runs the authentication and organization checks first, so a missing membership answers their error.
    super.tap do
      raise forbidden_error(code: "admin_required") unless current_membership.admin?
    end
  end
end
