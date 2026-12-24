# frozen_string_literal: true

module AiConversations
  class StreamJob < ApplicationJob
    queue_as do
      if ActiveModel::Type::Boolean.new.cast(ENV["SIDEKIQ_AI_AGENT"])
        :ai_agent
      else
        :default
      end
    end

    # The TTL frees the conversation when the job is lost.
    unique :until_executed, on_conflict: :raise, lock_ttl: 15.minutes

    def perform(ai_conversation:, message:)
      AiConversations::StreamService.call(ai_conversation:, message:)
    end

    # A conversation handles one message at a time, whatever the message: a second turn would answer
    # the tool calls that the first one is still running.
    def lock_key_arguments
      [arguments.first[:ai_conversation]]
    end
  end
end
