# frozen_string_literal: true

module Organizations
  # Copies a production organization's premium integrations and feature flags to its sandbox, so the sandbox never
  # gets features its production lacks. A full overwrite, idempotent; `changes` lists, per setting, what was added and
  # removed.
  class SyncSandboxSettingsService < BaseService
    Result = BaseResult[:sandbox_organization, :changes]

    SETTINGS = %i[premium_integrations feature_flags].freeze

    def initialize(organization:)
      @organization = organization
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

    attr_reader :organization

    def copy(production, sandbox)
      wanted = {
        premium_integrations: production.premium_integrations,
        feature_flags: production.feature_flags.select { FeatureFlag.valid?(it) }
      }

      SETTINGS.each do |setting|
        added = wanted[setting] - sandbox.public_send(setting)
        removed = sandbox.public_send(setting) - wanted[setting]
        result.changes[setting] = {added:, removed:} if added.any? || removed.any?
      end
      return if result.changes.empty?

      sandbox.update!(wanted)
      after_commit { ApiKeys::CacheService.expire_all_cache(sandbox) }
    end
  end
end
