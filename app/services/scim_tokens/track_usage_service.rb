# frozen_string_literal: true

module ScimTokens
  # Records the last use of a SCIM token, writing at most once a minute per token. A recent value on the loaded token
  # skips the write; the same condition stays in the query, so concurrent requests cannot write it twice.
  class TrackUsageService < BaseService
    Result = BaseResult

    def initialize(scim_token:, now: Time.current)
      @scim_token = scim_token
      @now = now
      super
    end

    def call
      return result if scim_token.last_used_at && scim_token.last_used_at > now - 1.minute

      stale = ScimToken.where(id: scim_token.id).where("last_used_at IS NULL OR last_used_at <= ?", now - 1.minute)
      stale.update_all(last_used_at: now) # rubocop:disable Rails/SkipsModelValidations, Lago/UpdateAllUpdatedAt -- last_used_at is internal usage data, not a client-visible change

      result
    end

    private

    attr_reader :scim_token, :now
  end
end
