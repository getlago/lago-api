# frozen_string_literal: true

module AuthenticableCustomerPortalUser
  extend ActiveSupport::Concern

  private

  def ready?(**args)
    raise unauthorized_error unless context[:customer_portal_user]
    # A portal link handed out before the deletion request stays valid for hours: the organization is closed meanwhile.
    raise forbidden_error(code: "organization_pending_deletion") if context[:customer_portal_user].organization.pending_deletion?

    super
  end

  def unauthorized_error
    GraphQL::ExecutionError.new("unauthorized", extensions: {status: :unauthorized, code: "unauthorized"})
  end
end
