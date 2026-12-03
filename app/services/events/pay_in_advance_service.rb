# frozen_string_literal: true

module Events
  class PayInAdvanceService < BaseService
    Result = BaseResult[:event]

    # `inline: true` bills in this process, in the caller's order, instead of enqueueing one job
    # per card: a backlog enqueued at once would contend on the advance state lock. `invoiced_at`
    # dates its invoices instead of the event's timestamp, so that a backlog is not invoiced past due.
    def initialize(event:, inline: false, invoiced_at: nil)
      @event = Events::CommonFactory.new_instance(source: event)
      @inline = inline
      @invoiced_at = invoiced_at
      super
    end

    def call
      return result unless billable_metric
      return result unless can_create_fee?
      return result if all_already_processed?

      # NOTE: Temporary condition to support both Postgres and Clickhouse (via kafka)
      if kafka_producer_enabled?
        # NOTE: when clickhouse, ignore event coming from postgres (Rest API)
        return result if event.id.present? && event.organization.clickhouse_events_store?

        # NOTE: without clickhouse, ignore events coming from kafka
        return result if event.id.nil? && !event.organization.clickhouse_events_store?
      end

      failure = nil

      metered_item_selections.each do |selection|
        next if already_processed?(selection.metered_item)

        unless inline
          enqueue_pay_in_advance_job(selection)
          next
        end

        # A failure stops this card only, as its own job would: the event's other cards still bill.
        bill_result = bill_now(selection.metered_item)
        failure ||= bill_result.error if bill_result && !billed?(bill_result)
      end

      return result.fail_with_error!(failure) if failure

      result.event = event
      result
    end

    private

    attr_reader :event, :inline, :invoiced_at

    delegate :billable_metric, :properties, to: :event

    def metered_item_selections
      @metered_item_selections ||= Events::PayInAdvanceMeteredItemsResolver.call!(event:).selections
    end

    def all_already_processed?
      metered_item_selections.present? && metered_item_selections.all? do |selection|
        already_processed?(selection.metered_item)
      end
    end

    def already_processed?(metered_item = nil)
      if metered_item&.contract_rate_card
        @processed_contract_rate_card_ids ||= Fee.from_organization(event.organization)
          .where(pay_in_advance_event_transaction_id: event.transaction_id)
          .pluck(:contract_rate_card_id)
          .to_set

        return @processed_contract_rate_card_ids.include?(metered_item.contract_rate_card.id)
      end

      return @charges_already_processed if defined?(@charges_already_processed)

      @charges_already_processed = Fee.from_organization_pay_in_advance(event.organization)
        .where(pay_in_advance_event_transaction_id: event.transaction_id)
        .exists?
    end

    def can_create_fee?
      # NOTE: `custom_agg` and `count_agg` are the only 2 aggregations
      #       that don't require a field set in property.
      #       For other aggregation, if the field isn't set we shouldn't create a fee/invoice.
      billable_metric.count_agg? || billable_metric.custom_agg? || properties[billable_metric.field_name].present?
    end

    def enqueue_pay_in_advance_job(selection)
      metered_item = selection.metered_item

      if metered_item.invoiceable?
        Invoices::CreatePayInAdvanceChargeJob.perform_later(metered_item:, timestamp: event.timestamp)
      else
        Fees::CreatePayInAdvanceJob.perform_later(metered_item:)
      end
    end

    # As the jobs enqueued above do.
    def bill_now(metered_item)
      billing_context = PayInAdvanceArguments.new(metered_item:).billing_context
      return unless billing_context

      if metered_item.invoiceable?
        Invoices::CreatePayInAdvanceChargeService.call(metered_item:, billing_context:, timestamp: invoiced_at || event.timestamp)
      else
        Fees::CreatePayInAdvanceService.call(metered_item:, billing_context:)
      end
    end

    # As for the jobs, a fee that already exists is billed, and an invoice that failed on taxes
    # is kept as a failed invoice.
    def billed?(bill_result)
      return true if bill_result.success?
      return false unless bill_result.error.is_a?(BaseService::ValidationFailure)

      messages = bill_result.error.messages
      messages[:pay_in_advance_event_transaction_id]&.include?("pay_in_advance_fee_already_exists") ||
        messages[:tax_error].present?
    end

    def kafka_producer_enabled?
      ENV["LAGO_KAFKA_BOOTSTRAP_SERVERS"].present? && ENV["LAGO_KAFKA_RAW_EVENTS_TOPIC"].present?
    end
  end
end
