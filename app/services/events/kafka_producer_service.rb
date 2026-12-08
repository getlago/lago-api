# frozen_string_literal: true

module Events
  class KafkaProducerService < BaseService
    Result = BaseResult

    EVENT_SOURCE = "http_ruby"

    def initialize(events:, organization:, catalog_events: false, sync: false)
      @events = Array.wrap(events)
      @organization = organization
      @catalog_events = catalog_events
      @sync = sync
      super
    end

    def call
      return result if ENV["LAGO_KAFKA_BOOTSTRAP_SERVERS"].blank?
      return result if topic.blank?

      messages = events.map { |event| build_message(event) }
      sync ? Karafka.producer.produce_many_sync(messages) : Karafka.producer.produce_many_async(messages)

      result
    end

    private

    attr_reader :events, :organization, :catalog_events, :sync

    # Native v2 requests never fall back to the subscription pipeline.
    # Other callers keep the existing topic selection.
    def catalog_pipeline?
      return @catalog_pipeline if defined?(@catalog_pipeline)

      @catalog_pipeline = catalog_events || organization.product_events_pipeline?
    end

    def topic
      catalog_pipeline? ? ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] : ENV["LAGO_KAFKA_RAW_EVENTS_TOPIC"]
    end

    def build_message(event)
      {
        topic:,
        payload: build_payload(event).to_json
      }
    end

    def build_payload(event)
      {
        organization_id: organization.id,
        external_customer_id: event.external_customer_id,
        **scope_key(event),
        transaction_id: event.transaction_id,
        # A float string drops the millisecond (.874 becomes .8739998), which ClickHouse truncates to .873
        timestamp: event.timestamp.strftime("%s.%L"),
        code: event.code,
        # NOTE: Default value to 0.0 is required for clickhouse parsing
        precise_total_amount_cents: event.precise_total_amount_cents.present? ? event.precise_total_amount_cents.to_s : "0.0",
        properties: event.properties,
        ingested_at: Time.zone.now.iso8601(3)[...-1],
        source: EVENT_SOURCE,
        source_metadata: {
          api_post_processed: !organization.clickhouse_events_store?
        }
      }
    end

    # The create services store external_contract_id in external_subscription_id;
    # the catalog tables key on the contract.
    def scope_key(event)
      if catalog_pipeline?
        {external_contract_id: event.external_subscription_id}
      else
        {external_subscription_id: event.external_subscription_id}
      end
    end
  end
end
