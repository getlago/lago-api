# frozen_string_literal: true

module Api
  module V1
    class EventsController < Api::V1::BaseController
      skip_audit_logs!

      before_action :ensure_organization_uses_clickhouse, only: [:index_enriched]

      ACTIONS_WITH_CACHED_API_KEY = %i[create batch estimate_instant_fees batch_estimate_instant_fees].freeze
      # Clients page through a list within a minute or two, and new events land all the time,
      # so the count is kept for a shorter time than the default.
      COUNT_CACHE_TTL = 5.minutes

      def create
        result = ::Events::CreateService.call(
          organization: current_organization,
          params: create_params,
          timestamp: Time.current.to_f,
          metadata: event_metadata
        )

        if result.success?
          render(
            json: ::V1::EventSerializer.new(
              result.event,
              root_name: "event"
            )
          )
        else
          render_error_response(result)
        end
      end

      def batch
        result = ::Events::CreateBatchService.call(
          organization: current_organization,
          events_params: batch_params,
          timestamp: Time.current.to_f,
          metadata: event_metadata
        )

        if result.success?
          render(
            json: ::CollectionSerializer.new(
              result.events,
              ::V1::EventSerializer,
              collection_name: "events"
            )
          )
        else
          render_error_response(result)
        end
      end

      def show
        event_scope = current_organization.clickhouse_events_store? ? Clickhouse::EventsRaw : Event
        event = event_scope.find_by(
          organization_id: current_organization.id,
          transaction_id: params[:id]
        )

        return not_found_error(resource: "event") unless event

        render(
          json: ::V1::EventSerializer.new(
            event,
            root_name: "event"
          )
        )
      end

      def index
        result = EventsQuery.call(
          organization: current_organization,
          pagination: {
            page: page_number,
            limit: page_size
          },
          filters: index_filters
        )

        if result.success?
          render(
            json: ::CollectionSerializer.new(
              result.events,
              ::V1::EventSerializer,
              collection_name: "events",
              meta: cached_pagination_metadata(result.events, key: "events")
            )
          )
        else
          render_error_response(result)
        end
      end

      def index_enriched
        set_beta_header!

        result = EventsQuery.call(
          organization: current_organization,
          pagination: {
            page: page_number,
            limit: page_size
          },
          filters: index_filters.to_h.merge(enriched: true)
        )

        if result.success?
          render(
            json: ::CollectionSerializer.new(
              result.events,
              ::V1::EventEnrichedSerializer,
              collection_name: "events",
              meta: cached_pagination_metadata(result.events, key: "events_enriched")
            )
          )
        else
          render_error_response(result)
        end
      end

      def estimate_instant_fees
        result = Fees::EstimateInstant::PayInAdvanceService.call(
          organization: current_organization,
          params: create_params
        )

        if result.success?
          render(
            json: {fees: result.fees}
          )
        else
          render_error_response(result)
        end
      end

      def batch_estimate_instant_fees
        fees = []
        batch_params[:events].group_by { |h| h[:external_subscription_id] }.each do |external_subscription_id, events|
          fees += Fees::EstimateInstant::BatchPayInAdvanceService.call!(
            organization: current_organization,
            external_subscription_id:,
            events:
          ).fees
        end

        render(
          json: {fees: fees}
        )
      end

      def estimate_fees
        result = Fees::EstimatePayInAdvanceService.call(
          organization: current_organization,
          params: create_params
        )

        if result.success?
          render(
            json: ::CollectionSerializer.new(
              result.fees,
              ::V1::FeeSerializer,
              collection_name: "fees",
              includes: %i[applied_taxes]
            )
          )
        else
          render_error_response(result)
        end
      end

      private

      # external_contract_id is the v2 alias for external_subscription_id, folded
      # into external_subscription_id when the event is stored (Events::Create*
      # services). It is permitted here so it reaches those services, but not on
      # the estimate/index surfaces, which resolve the id against subscriptions
      # and are not contract-aware yet.
      def create_params
        params
          .require(:event)
          .permit(
            :transaction_id,
            :code,
            :timestamp,
            :external_subscription_id,
            :external_contract_id,
            :precise_total_amount_cents,
            properties: {}
          )
      end

      def batch_params
        params
          .permit(
            events: [
              :transaction_id,
              :code,
              :timestamp,
              :external_subscription_id,
              :external_contract_id,
              :precise_total_amount_cents,
              properties: {} # rubocop:disable Style/HashAsLastArrayItem
            ]
          ).to_h.deep_symbolize_keys
      end

      def index_filters
        params.permit(
          :code,
          :external_subscription_id,
          :timestamp_from_started_at,
          :timestamp_from,
          :timestamp_to
        )
      end

      # COUNT(*) over an organization's events is the slowest part of the list: cache it as invoices do.
      # A subscription's count is indexed and clients reconcile it with their logs, so it stays exact.
      def cached_pagination_metadata(events, key:)
        return pagination_metadata(events) if index_filters[:external_subscription_id].present?

        pagination_metadata(
          events,
          key:,
          organization_id: current_organization.id,
          # The events of a ClickHouse organization live in another store, with another count.
          params: index_filters.merge(clickhouse_events_store: current_organization.clickhouse_events_store?),
          ttl: COUNT_CACHE_TTL
        )
      end

      def event_metadata
        {
          user_agent: request.user_agent,
          ip_address: request.remote_ip
        }
      end

      def track_api_key_usage?
        action_name&.to_sym != :create
      end

      def resource_name
        "event"
      end

      def cached_api_key?
        ACTIONS_WITH_CACHED_API_KEY.include?(action_name&.to_sym)
      end
    end
  end
end
