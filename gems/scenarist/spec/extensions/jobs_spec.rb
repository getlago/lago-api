# frozen_string_literal: true

require "scenarist/jobs/active_job"

RSpec.describe Scenarist::Jobs do
  it "runs the jobs after the action of each step, before its result is compared" do
    events = []
    config = Scenarist.build do |each_config|
      each_config.use Scenarist::Standard
      each_config.action "work", takes: %w[expect], call: ->(*) { events << :action }
      each_config.option "note", on: :all, after: ->(*) { events << :compared }
      each_config.use described_class, drain: ->(context) { events << [:jobs, context.class] }
    end
    run_scenario(config, "description: x\nsteps:\n  - work:\n    note: x\n")

    expect(events).to eq([:action, [:jobs, Scenarist::Context], :compared])
  end

  describe Scenarist::Jobs::ActiveJob do
    before do
      performed = []
      stub_const("PERFORMED", performed)
      stub_const("SampleJob", Class.new(ActiveJob::Base) do
        def perform(name, again: false)
          PERFORMED << name
          self.class.perform_later("#{name} again") if again
        end
      end)
      ActiveJob::Base.queue_adapter = :test
      ActiveJob::Base.logger = nil
    end

    it "runs the enqueued jobs, and the jobs they enqueue, until none is left" do
      SampleJob.perform_later("first", again: true)
      SampleJob.set(wait: 3600).perform_later("later")

      described_class.new.call(nil)

      expect(PERFORMED).to eq(["first", "later", "first again"])
      expect(ActiveJob::Base.queue_adapter.enqueued_jobs).to be_empty
    end
  end
end
