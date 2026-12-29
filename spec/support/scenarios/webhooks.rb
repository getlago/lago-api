# frozen_string_literal: true

module Scenarios
  # The `webhooks` step: the bodies the app posts to the endpoint of the organization, in order. The
  # endpoint is created with the organization when a step reads `webhooks`, or when `webhook_endpoint` is true.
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
          # The endpoint makes every request that sends a webhook slower: only a scenario that reads them gets it.
          reads = context.scenario.steps.any? { |step| step.action == "webhooks" }
          next unless context.scenario.key("organization").fetch("webhook_endpoint", reads)

          context.bindings["organization"].webhook_endpoints.create!(webhook_url: URL)
          Scenarist::RecordedCalls::WebMock.capture(context, recorder, URL)
        }
      )
    end
  end
end
