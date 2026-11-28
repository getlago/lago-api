# frozen_string_literal: true

require "rails_helper"

RSpec.describe ::BaseService do
  subject(:service) { described_class.new }

  before_all do
    create_default(:organization)
    create_default(:customer)
    create_default(:plan)
  end

  it { is_expected.to be_a(AfterCommitEverywhere) }
  it { is_expected.to respond_to(:call) }
  it { is_expected.to respond_to(:call_async) }
  it { is_expected.to respond_to(:call_with_middlewares) }

  it { is_expected.to use_middleware(Middlewares::LogTracerMiddleware) }

  describe BaseService::NextWindowThrottlingError do
    subject(:error) { described_class.new(provider_name: :quickbooks) }

    it "is not a regular throttling error" do
      expect(error).not_to be_a(BaseService::ThrottlingError)
    end

    it "carries the provider name and waits 60 seconds by default" do
      expect(error.provider_name).to eq(:quickbooks)
      expect(error.retry_after).to eq(60.seconds)
    end

    it "says the provider is rate limited" do
      expect(error.message).to eq("Service quickbooks is rate limited. Retrying at the next window.")
    end

    context "with a retry delay" do
      subject(:error) { described_class.new(provider_name: :quickbooks, retry_after: 5.minutes) }

      it "carries it" do
        expect(error.retry_after).to eq(5.minutes)
      end
    end
  end

  context "with activity_loggable" do
    let(:service_class) do
      action = activity_loggable_action
      after_commit = activity_loggable_after_commit
      Class.new(described_class) do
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
    let(:activity_loggable_after_commit) { false }

    let(:subscription) { create(:subscription, name: "My Subscription") }

    def test_service_with_activity_loggable(after_commit:, action_match_updated: false)
      expect(service_class).to use_middleware(Middlewares::ActivityLogMiddleware)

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
  end

  describe ".use" do
    let(:middleware) { Class.new(Middlewares::BaseMiddleware) }
    let(:service) { Class.new(BaseService) }

    it "adds a middleware to the service" do
      service.use(middleware)

      expect(service.middlewares.map(&:first)).to include(middleware)
    end

    context "when adding multiple time the same middleware" do
      before { service.use(middleware) }

      it "raises an error" do
        expect { service.use(middleware) }.to raise_error(Middlewares::AlreadyAddedError)
      end

      context "when on conflict append" do
        it "adds the middleware a second time" do
          service.use(middleware, on_conflict: :append)

          expect(service.middlewares.map(&:first)).to include(middleware, middleware)
        end
      end

      context "when on conflict replace" do
        it "adds the middleware a second time" do
          service.use(middleware, count: 2, on_conflict: :replace)

          expect(service.middlewares.map(&:first)).to include(middleware)

          found_middleware = service.middlewares.find { |m| m.first == middleware }
          expect(found_middleware.last[:count]).to eq(2)
        end
      end

      context "when on conflict ignore" do
        it "adds the middleware a second time" do
          service.use(middleware, count: 2, on_conflict: :ignore)

          expect(service.middlewares.map(&:first)).to include(middleware)

          found_middleware = service.middlewares.find { |m| m.first == middleware }
          expect(found_middleware.last).to eq({})
        end
      end
    end
  end

  context "when a write hits a unique index" do
    subject(:result) { service_class.call(tax:, fields:) }

    # Writes a copy of the tax past its uniqueness validation, as a concurrent request does.
    let(:service_class) do
      Class.new(described_class) do
        const_set(:Result, BaseResult)

        def initialize(tax:, fields:)
          @tax = tax
          @fields = fields
          super
        end

        def call
          Tax.insert!(@tax.attributes.except("id")) # rubocop:disable Rails/SkipsModelValidations
          result
        rescue ActiveRecord::RecordNotUnique => e
          unique_index_failure!(e, @fields)
        end
      end
    end
    let(:tax) { create(:tax) }
    let(:fields) { {"idx_unique_tax_code_per_organization" => :code} }

    it "answers as the uniqueness validation of the index's field" do
      expect(result.error).to be_a(BaseService::ValidationFailure)
      expect(result.error.messages).to eq(code: ["value_already_exist"])
    end

    context "when the index is not one of the fields" do
      let(:fields) { {"index_products_on_organization_id_and_code" => :code} }

      it "raises the database error" do
        expect { result }.to raise_error(ActiveRecord::RecordNotUnique)
      end
    end
  end
end
