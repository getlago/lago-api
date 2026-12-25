# frozen_string_literal: true

module Scenarios
  # ENV as a scenario sets it, over the ENV of the process.
  module Env
    # The ENV of the process, before a scenario stubs it.
    BEFORE = ENV

    module_function

    def merge(context, variables)
      stub(context) { |env| env.merge!(variables) }
    end

    def remove(context, names)
      stub(context) { |env| env.except!(*names) }
    end

    def stub(context)
      env = (context.state(self)[:env] ||= {})
      yield env
      context.host.stub_const("ENV", BEFORE.to_h.merge(env))
    end
  end
end
