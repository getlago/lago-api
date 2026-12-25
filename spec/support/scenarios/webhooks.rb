# frozen_string_literal: true

module Scenarios
  # The `webhooks` step: the bodies the app posts to the endpoint of the organization, in order. The
  # endpoint is created with the organization, unless its `webhook_endpoint` is false.
  class Webhooks
    # The endpoint of the organization: the runner records what the app posts to it.
    URL = "https://webhooks.scenarios.test/lago"

    def install(config)
      config.use Scenarist::RecordedCalls.new(
        name: "webhooks",
        filter: Scenarist::RecordedCalls::Patterns.new(argument: "types", field: "webhook_type", known: -> { SendWebhookJob::WEBHOOK_SERVICES.keys }),
        validate: lambda { |_step, at, load|
          at.call("`webhooks` needs the webhook endpoint of the organization") if load.key("organization")["webhook_endpoint"] == false
        },
        start: lambda { |context, recorder|
          next if context.scenario.key("organization")["webhook_endpoint"] == false

          context.bindings["organization"].webhook_endpoints.create!(webhook_url: URL)
          Scenarist::RecordedCalls::WebMock.capture(context, recorder, URL)
        }
      )
    end
  end
end
