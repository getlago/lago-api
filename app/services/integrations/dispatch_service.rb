# frozen_string_literal: true

module Integrations
  # Called by billing code when something happens to a record. It enqueues one job per integration of the
  # customer that subscribes to the event, after commit. Billing code never names an integration.
  class DispatchService < ::BaseService
    Result = BaseResult[:enqueued]

    # The reasons to sync a record for a link, by event.
    GUARDS = {
      invoice_finalized: ->(invoice, link) { !invoice.self_billed && invoice.finalized? && link.integration.sync_invoices }
    }.freeze

    def initialize(event:, record:, categories: nil)
      @event = event.to_sym
      @record = record
      @categories = categories&.map(&:to_sym)

      super
    end

    def call
      result.enqueued = []
      legacy_jobs = Set.new

      links.each do |link|
        definition = Lago::Integrations.find_for(link.integration)
        subscription = definition&.subscription(event)
        next unless subscription
        next if categories&.exclude?(definition.category)
        next unless GUARDS.fetch(event).call(record, link)
        next if subscription.skip_if&.call(record)

        if subscription.legacy_job
          # A job of the previous structure finds its link itself: one per record is enough.
          next unless legacy_jobs.add?(subscription.legacy_job)

          subscription.legacy_job_class.perform_after_commit(record.model_name.param_key.to_sym => record)
        else
          Integrations::HandleEventJob.perform_after_commit(event.to_s, record, link)
        end

        result.enqueued << definition.name
      end

      result
    end

    private

    attr_reader :event, :record, :categories

    def links
      record.customer.integration_customers.includes(:integration).order(:created_at, :id)
    end
  end
end
