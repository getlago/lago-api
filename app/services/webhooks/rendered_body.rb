# frozen_string_literal: true

module Webhooks
  # The sender already rendered the object as it was at the time of the event.
  RenderedBody = Data.define(:body) do
    def for_webhook! = self

    def serialize = body.to_h
  end
end
