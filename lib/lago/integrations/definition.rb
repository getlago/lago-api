# frozen_string_literal: true

module Lago
  module Integrations
    # What one integration declares about itself. Class names are kept as strings and resolved when used,
    # so a definition survives code reloading.
    class Definition
      CATEGORIES = %i[accounting crm tax].freeze
      EVENTS = %i[invoice_finalized].freeze

      Subscription = Data.define(:event, :handler, :legacy_job, :skip_if) do
        def handler_class
          handler&.constantize
        end

        def legacy_job_class
          legacy_job&.constantize
        end
      end

      attr_reader :name, :transport_options

      def initialize(name)
        @name = name.to_s
        @subscriptions = {}
        @transport_options = {}
      end

      def model(class_name = nil)
        class_name ? @model = class_name.to_s : @model
      end

      def category(value = nil)
        value ? @category = value.to_sym : @category
      end

      def transport(kind = nil, **options)
        return @transport unless kind

        @transport_options = options
        @transport = kind.to_sym
      end

      # handler: a Integrations::Sync::BaseService subclass, run in Integrations::HandleEventJob.
      # legacy_job: a job of the previous structure, enqueued as is while its integration is not moved yet.
      # skip_if: called with the record, an extra reason not to sync it.
      def on(event, handler: nil, legacy_job: nil, skip_if: nil)
        raise ArgumentError, "#{name}: unknown event #{event}" unless EVENTS.include?(event.to_sym)
        raise ArgumentError, "#{name}: #{event} needs a handler or a legacy job" unless handler.present? ^ legacy_job.present?

        @subscriptions[event.to_sym] = Subscription.new(event: event.to_sym, handler:, legacy_job:, skip_if:)
      end

      def subscription(event)
        @subscriptions[event.to_sym]
      end

      def validate!
        raise ArgumentError, "#{name}: model is missing" if model.blank?
        raise ArgumentError, "#{name}: category must be one of #{CATEGORIES.join(", ")}" unless CATEGORIES.include?(category)
      end
    end
  end
end
