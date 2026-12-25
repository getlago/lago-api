# frozen_string_literal: true

module Scenarios
  # `perform_billing` runs the billing clocks at the current time of the example (ScenariosHelper#perform_billing).
  class Billing
    def install(config)
      config.action "perform_billing",
        binds: false,
        validate: ->(step, at, _load) { at.call("`perform_billing` takes no argument") unless step.args.nil? },
        call: lambda { |context, _step|
          context.host.perform_billing
          nil
        }
    end
  end
end
