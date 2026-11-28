# frozen_string_literal: true

RSpec.describe Middlewares::ActivityLogMiddleware do
  let(:service_class) do
    action = activity_loggable_action
    after_commit = activity_loggable_after_commit
    Class.new(BaseService) do
      const_set(:Result, BaseResult[:subscription])

      activity_loggable(action: action, record: -> { subscription }, after_commit:)

      def initialize(subscription:)
        @subscription = subscription
        super()
      end

      def call
        subscription.update!(name: "Updated Subscription")

        result.subscription = subscription
        result
      end

      private

      attr_reader :subscription
    end
  end
  let(:subscription) { create(:subscription, name: "My Subscription") }
  let(:activity_loggable_after_commit) { false }

  before_all do
    create_default(:organization)
    create_default(:customer)
    create_default(:plan)
  end

  def test_service_with_activity_loggable(after_commit:, action_match_updated: false)
    expect(service_class).to use_middleware(described_class)

    allow(Utils::ActivityLog).to receive(:produce).and_wrap_original do |m, *args, **kwargs, &block|
      if action_match_updated
        # For "updated" actions, `Utils::ActivityLog#produce` will execute `BaseService#call` method so subscription is not yet updated here
        expect(subscription.name).to eq("My Subscription")
      else
        # For other actions, `Utils::ActivityLog#produce` is executed after `BaseService#call` method so subscription is already updated here
        expect(subscription.name).to eq("Updated Subscription")
      end

      result = m.call(*args, **kwargs, &block)

      # Test that `Utils::ActivityLog#produce` returns the result of the service call
      expect(result).to be_success
      expect(result.subscription).to eq(subscription)
      expect(result.subscription.name).to eq("Updated Subscription")

      result
    end

    result = service_class.call(subscription:)

    expect(Utils::ActivityLog).to have_produced(activity_loggable_action).with(subscription).after_commit(after_commit)

    expect(result).to be_success
    expect(result.subscription).to eq(subscription)
    expect(result.subscription.name).to eq("Updated Subscription")
  end

  context "when action matches /updated/" do
    let(:activity_loggable_action) { "subscription.updated" }

    context "when after_commit is true" do
      let(:activity_loggable_after_commit) { true }

      it "produces the activity log after commit" do
        test_service_with_activity_loggable(after_commit: true, action_match_updated: true)
      end
    end

    context "when after_commit is false" do
      let(:activity_loggable_after_commit) { false }

      it "produces the activity log before commit" do
        test_service_with_activity_loggable(after_commit: false, action_match_updated: true)
      end
    end
  end

  context "when action does not match /updated/" do
    let(:activity_loggable_action) { "subscription.started" }

    context "when after_commit is true" do
      let(:activity_loggable_after_commit) { true }

      it "produces the activity log" do
        test_service_with_activity_loggable(after_commit: true, action_match_updated: false)
      end
    end

    context "when after_commit is false" do
      let(:activity_loggable_after_commit) { false }

      it "produces the activity log" do
        test_service_with_activity_loggable(after_commit: false, action_match_updated: false)
      end
    end
  end

  describe "condition" do
    # The condition reads the result, which only exists once the service has run.
    let(:service_class) do
      action = activity_loggable_action
      Class.new(BaseService) do
        const_set(:Result, BaseResult[:subscription])

        activity_loggable(action:, record: -> { subscription }, condition: -> { result.subscription&.name == "Updated Subscription" })

        def initialize(subscription:, rename: true, fail: false)
          @subscription = subscription
          @rename = rename
          @fail = fail
          super()
        end

        def call
          subscription.update!(name: "Updated Subscription") if rename
          result.subscription = subscription
          return result.service_failure!(code: "failed", message: "failed") if fail

          result
        end

        private

        attr_reader :subscription, :rename, :fail
      end
    end

    before { allow(Utils::ActivityLog).to receive(:produce).and_call_original }

    context "when action does not match /updated/" do
      let(:activity_loggable_action) { "subscription.created" }

      it "evaluates the condition after the service, on what it built" do
        service_class.call(subscription:)

        expect(Utils::ActivityLog).to have_received(:produce).with(subscription, "subscription.created", after_commit: true)
      end

      it "produces nothing when the condition is false after the service" do
        service_class.call(subscription:, rename: false)

        expect(Utils::ActivityLog).not_to have_received(:produce)
      end

      it "produces nothing when the service fails, even if the condition holds on its own result" do
        result = service_class.call(subscription:, fail: true)

        expect(result).to be_failure
        expect(Utils::ActivityLog).not_to have_received(:produce)
      end
    end

    context "when action matches /updated/" do
      let(:activity_loggable_action) { "subscription.updated" }

      it "evaluates the condition before the service, which the log wraps" do
        service_class.call(subscription:)

        expect(Utils::ActivityLog).not_to have_received(:produce)
      end
    end
  end
end
