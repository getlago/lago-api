# frozen_string_literal: true

module Organizations
  # Copies a production organization's premium integrations and feature flags to its sandbox, so the sandbox never
  # gets features its production lacks. A full overwrite, idempotent; `changes` lists, per setting, what was added and
  # removed.
  #
  # The sandbox keeps its own login methods, except that its SSO ones can only be served by its production: the ones
  # production no longer serves are dropped (production's served methods replace them when none would be left), and the
  # `enabled_sso_methods` production just turned on are added, so its SSO users still reach the sandbox.
  class SyncSandboxSettingsService < BaseService
    Result = BaseResult[:sandbox_organization, :changes]

    SETTINGS = %i[premium_integrations feature_flags].freeze

    def initialize(organization:, enabled_sso_methods: [])
      @organization = organization
      @enabled_sso_methods = enabled_sso_methods
      super
    end

    def call
      result.changes = {}

      ActiveRecord::Base.transaction do
        # A fresh instance read under the lock: the caller's object can predate a toggle committed meanwhile, and
        # copying from it would undo that toggle on the sandbox. Its environment is read there too, as a link can
        # have made it a sandbox since the caller loaded it.
        locked = SandboxLockService.call!(organization: Organization.find(organization.id), allow_sandbox: true,
          lock_sandbox: true)
        next unless locked.organization.production?

        sandbox = locked.sandbox_organization
        next unless sandbox

        copy(locked.organization, sandbox)
        result.sandbox_organization = sandbox
      end

      result
    end

    private

    attr_reader :organization, :enabled_sso_methods

    def copy(production, sandbox)
      wanted = {
        premium_integrations: production.premium_integrations,
        feature_flags: production.feature_flags.select { FeatureFlag.valid?(it) },
        authentication_methods: sandbox_authentication_methods(production, sandbox)
      }

      (SETTINGS + [:authentication_methods]).each do |setting|
        added = wanted[setting] - sandbox.public_send(setting)
        removed = sandbox.public_send(setting) - wanted[setting]
        result.changes[setting] = {added:, removed:} if added.any? || removed.any?
      end
      return if result.changes.empty?

      sandbox.update!(wanted)
      after_commit { ApiKeys::CacheService.expire_all_cache(sandbox) }
    end

    def sandbox_authentication_methods(production, sandbox)
      served = production.served_sso_authentication_methods
      unserved = AuthenticationMethods::PREMIUM_AUTHENTICATION_METHODS - served
      methods = (sandbox.authentication_methods - unserved) | (enabled_sso_methods & served)

      methods.presence || (production.authentication_methods - unserved).presence || production.authentication_methods.dup
    end
  end
end
