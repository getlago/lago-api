# frozen_string_literal: true

module FindsAgentStorefront
  extend ActiveSupport::Concern

  private

  def find_agent_storefront(id)
    storefront = ::Integrations::AgentStorefrontIntegration.find_by(id:)
    return unless storefront&.organization&.agent_storefront_enabled?
    # The claim pages have no session, so the organization gates miss them.
    raise forbidden_error(code: "organization_pending_deletion") if storefront.organization.pending_deletion?

    storefront
  end
end
