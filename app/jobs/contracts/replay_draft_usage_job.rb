# frozen_string_literal: true

module Contracts
  # Publishing a draft no longer replays its usage billed in advance. Kept for one release so the
  # jobs enqueued before the deploy finish without billing.
  class ReplayDraftUsageJob < ApplicationJob
    queue_as do
      if ActiveModel::Type::Boolean.new.cast(ENV["SIDEKIQ_EVENTS"])
        :events
      else
        :default
      end
    end

    def perform(_contract, _published_at)
    end
  end
end
