# frozen_string_literal: true

module Contracts
  # Bills the usage priced in advance that a contract received while it was a draft. The pay in
  # advance path skips a contract that is not billable, so a draft published after its start
  # replays its events from its start. Each event goes through Events::PayInAdvanceService, which
  # skips an event already billed on the same card: a replay run twice, or racing the live path,
  # bills each event once.
  class ReplayDraftUsageService < BaseService
    Result = BaseResult

    # Events are read and billed in (timestamp, transaction_id) order, which stateful aggregations
    # (sum with negative values, unique count, custom) price from: a window of time at once, so
    # that ClickHouse deduplicates one window per query, and in batches within it.
    WINDOW = 1.day
    BATCH_SIZE = 1_000

    def initialize(contract:, published_at:)
      @contract = contract
      @published_at = published_at
      super
    end

    def call
      return result unless contract.active? && contract.started_at < published_at

      billable_metric_codes.each do |code|
        each_batch(code) do |events|
          billed = billed_by_terminated_contract(events)

          events.each do |event|
            next if billed.include?(event.transaction_id)

            bill(event)
          end
        end
      end

      # Raised once the other events are billed, as a job would fail for its own event only.
      raise failure if failure

      result
    end

    private

    attr_reader :contract, :published_at, :failure

    delegate :organization, to: :contract

    def billable_metric_codes
      BillableMetric.where(
        id: Product.metered.where(
          id: RateCard.where(id: contract.applied_rate_cards.select(:rate_card_id), billing_timing: :advance).select(:product_id)
        ).select(:billable_metric_id)
      ).order(:code).pluck(:code)
    end

    # Transient errors propagate, so that the job retries. A failure of one event does not stop
    # the others.
    def bill(event)
      Events::PayInAdvanceService.call!(event:, inline: true)
    rescue BaseService::FailedResult => e
      @failure ||= e
    end

    # The last window has no upper bound: an event ingested while the publication committed, or
    # sent during the draft with a later timestamp, was not billed by the live path either.
    # Windows share their bounds, and the dedup absorbs an event read twice.
    def each_batch(code, &)
      from = contract.started_at

      loop do
        to = from + WINDOW
        last_window = to > Time.current
        each_batch_in_window(code, from:, to: (to unless last_window), &)
        break if last_window

        from = to
      end
    end

    def each_batch_in_window(code, from:, to:)
      cursor = nil

      loop do
        batch = events_batch(code, from: cursor&.timestamp || from, to:, cursor:)
        yield batch if batch.any?
        break if batch.size < BATCH_SIZE

        cursor = batch.last
      end
    end

    # The store reads from the cursor's timestamp, and the condition keeps the events sharing it
    # that come after the cursor. Ties follow the order each store prices them in: ingestion
    # (created_at, id) in PostgreSQL, transaction_id in ClickHouse.
    def events_batch(code, from:, to:, cursor:)
      store = events_store(code, from:, to:)
      scope = store.events(force_from: true)

      if store.is_a?(Events::Stores::ClickhouseStore)
        if cursor
          # A microsecond literal: the ClickHouse adapter quotes a Time to the whole second.
          timestamp = cursor.timestamp.utc.strftime("%Y-%m-%d %H:%M:%S.%6N")
          scope = scope.where("timestamp > ? OR (timestamp = ? AND transaction_id > ?)", timestamp, timestamp, cursor.transaction_id)
        end

        scope = scope.reorder(Arel.sql("timestamp ASC, transaction_id ASC")).limit(BATCH_SIZE)
        Events::Stores::Utils::ClickhouseConnection.with_retry { scope.to_a }
      else
        if cursor
          scope = scope.where("(events.timestamp, events.created_at, events.id) > (?, ?, ?::uuid)", cursor.timestamp, cursor.created_at, cursor.id)
        end

        scope.reorder(timestamp: :asc, created_at: :asc, id: :asc).limit(BATCH_SIZE).to_a
      end
    end

    def events_store(code, from:, to:)
      Events::Stores::StoreFactory.new_instance(
        organization:,
        billing_context: Billing::Context.from(contract:),
        boundaries: {from_datetime: from, to_datetime: to},
        code:
      )
    end

    # A terminated contract with the same external id billed its events on its own cards, which
    # the dedup of Events::PayInAdvanceService does not see.
    def billed_by_terminated_contract(events)
      return Set.new if terminated_card_ids.empty?

      Fee.where(organization:, pay_in_advance_event_transaction_id: events.map(&:transaction_id), contract_rate_card_id: terminated_card_ids)
        .pluck(:pay_in_advance_event_transaction_id).to_set
    end

    def terminated_card_ids
      @terminated_card_ids ||= ContractRateCard.with_discarded.where(
        contract_id: organization.contracts.terminated.where(external_id: contract.external_id).where.not(id: contract.id).select(:id)
      ).pluck(:id)
    end
  end
end
