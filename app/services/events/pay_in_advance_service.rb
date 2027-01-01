# frozen_string_literal: true

module Events
  class PayInAdvanceService < BaseService
    Result = BaseResult[:event]

    def initialize(event:)
      @event = Events::CommonFactory.new_instance(source: event)
      super
    end

    def call
      return result unless billable_metric
      # The REST gate refuses the events of a deactivated organization, but those already queued or sent straight to
      # Kafka still get here. They are not billed after its reactivation either.
      return result if event.organization.billing_paused?
      return result unless can_create_fee?
      return result if all_already_processed?

      # NOTE: Temporary condition to support both Postgres and Clickhouse (via kafka)
      # An event saved in Postgres is always billed here, even if the organization has since
      # switched to Clickhouse: events-processor skips it, as it was produced with api_post_processed.
      if kafka_producer_enabled?
        # NOTE: without clickhouse, ignore events coming from kafka
        return result if event.id.nil? && !event.organization.clickhouse_events_store?
      end

      metered_item_selections.each do |selection|
        next if already_processed?(selection.metered_item)

        enqueue_pay_in_advance_job(selection)
      end

      result.event = event
      result
    end

    private

    attr_reader :event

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
      billable_metric.count_agg? || billable_metric.custom_agg? ||
        (properties[billable_metric.field_name].present? && billable_metric.pay_in_advance_value_valid?(properties))
    end

    def enqueue_pay_in_advance_job(selection)
      metered_item = selection.metered_item

      if metered_item.invoiceable?
        Invoices::CreatePayInAdvanceChargeJob.set(wait: merge_delay).perform_later(metered_item:, timestamp: event.timestamp)
      else
        Fees::CreatePayInAdvanceJob.set(wait: merge_delay).perform_later(metered_item:)
      end
    end

    # An event consumed from Kafka already waited for Clickhouse, one saved in Postgres did not.
    # When the organization reads Clickhouse, give the row the same time to land before aggregating.
    def merge_delay
      return if event.id.nil?
      return unless Events::Stores::StoreFactory.store_class(organization: event.organization) == Events::Stores::ClickhouseStore

      Events::Stores::ClickhouseStore::CLICKHOUSE_MERGE_DELAY
    end

    def kafka_producer_enabled?
      ENV["LAGO_KAFKA_BOOTSTRAP_SERVERS"].present? && ENV["LAGO_KAFKA_RAW_EVENTS_TOPIC"].present?
    end
  end
end
