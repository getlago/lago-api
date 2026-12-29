# frozen_string_literal: true

module RequiredOrganization
  extend ActiveSupport::Concern

  private

  def ready?(**args)
    raise organization_error("Login method not allowed for this organization") if context[:organization_refused_for_session]
    raise organization_error("Missing organization id") unless current_organization
    raise organization_error("Missing membership") unless current_membership
    raise organization_error("Not in organization") unless user_is_member_of_organization?
    # An organization pending deletion, or its sandbox, stays closed until the purge: a request cannot be canceled.
    raise forbidden_error(code: "organization_pending_deletion") if current_organization.pending_deletion?
    # A self-serve production organization waiting for a payment method opens only once billing-accounts activates it.
    raise forbidden_error(code: "organization_inactive") if current_organization.awaiting_payment_method?

    super
  end

  def current_organization
    context[:current_organization]
  end

  def current_membership
    context[:current_membership]
  end

  def user_is_member_of_organization?
    return false unless context[:current_user]

    context[:current_user].id == current_membership.user_id && current_membership.organization_id == current_organization.id
  end

  def organization_error(message)
    GraphQL::ExecutionError.new(message, extensions: {status: :forbidden, code: "forbidden"})
  end
end
