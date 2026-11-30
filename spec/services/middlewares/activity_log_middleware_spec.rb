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

    result = service_class.call(subscription:)

    # Around an updated action, the log diffs the record before and after the service.
    # After any other action, the record is already updated and the log has no diff.
    changes = action_match_updated ? a_hash_including(name: ["My Subscription", "Updated Subscription"]) : {}
    expect(Utils::ActivityLog).to have_produced(activity_loggable_action).with(subscription).after_commit(after_commit)
      .with_options(changes:)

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
end
