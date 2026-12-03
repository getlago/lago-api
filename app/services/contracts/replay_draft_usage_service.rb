# frozen_string_literal: true

module Contracts
  # Bills the usage priced in advance that a contract received while it was a draft. The pay in
  # advance path skips a contract that is not billable, so a draft published after its start
  # replays its events from its start. Each event goes through Events::PayInAdvanceService, which
  # skips an event already billed on the same card: a replay run twice, or racing the live path,
  # bills each event once.
  class ReplayDraftUsageService < BaseService
    Result = BaseResult

    # Events are read and billed in the order stateful aggregations (sum with negative values,
    # unique count, custom) price them, a day at a time. The ClickHouse primary key stops at the
    # day, so each batch reads its whole day again: large batches keep that cost down.
    WINDOW = 1.day
    BATCH_SIZE = 10_000

    def initialize(contract:, published_at:)
      @contract = contract
      @published_at = published_at
      super
    end

    def call
      return result unless contract.active? && contract.started_at < published_at

      card_ids_by_code.keys.sort.each do |code|
        each_batch(code) do |events|
          billed = billed_transaction_ids(code, events)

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

    def card_ids_by_code
      @card_ids_by_code ||= contract.applied_rate_cards.metered_in_advance
        .joins(rate_card: {product: :billable_metric})
        .pluck("billable_metrics.code", "contract_rate_cards.id")
        .group_by(&:first)
        .transform_values { it.map(&:last) }
    end

    # Transient errors propagate, so that the job retries. A failure of one event does not stop
    # the others. Invoices are dated at the publication, when this usage became billable.
    def bill(event)
      Events::PayInAdvanceService.call!(event:, inline: true, invoiced_at: published_at)
    rescue BaseService::FailedResult => e
      @failure ||= e
    end

    # Windows share their bounds, and the dedup absorbs an event read twice. The last window has no
    # upper timestamp, which keeps the events sent during the draft with a later timestamp. It ends
    # on ingestion instead, when it is read: an event ingested later reaches an active contract,
    # which the live path bills.
    def each_batch(code, &)
      from = replay_from(code)

      loop do
        to = from + WINDOW

        if to > Time.current
          each_batch_in_window(code, from:, to: nil, ingested_until: Time.current, &)
          break
        end

        each_batch_in_window(code, from:, to:, ingested_until: nil, &)
        from = to
      end
    end

    def each_batch_in_window(code, from:, to:, ingested_until:)
      cursor = nil

      loop do
        batch = events_batch(code, from: cursor&.timestamp || from, to:, cursor:, ingested_until:)
        yield batch if batch.any?
        break if batch.size < BATCH_SIZE

        cursor = batch.last
      end
    end

    # The store reads from the cursor's timestamp, and the condition keeps the events sharing it
    # that come after the cursor. Ties follow the order each store prices them in: ingestion
    # (created_at, id) in PostgreSQL, transaction_id in ClickHouse.
    def events_batch(code, from:, to:, cursor:, ingested_until:)
      store = events_store(code, from:, to:)

      if store.is_a?(Events::Stores::ClickhouseStore)
        clickhouse_batch(store, cursor, ingested_until)
      else
        postgres_batch(store, cursor, ingested_until)
      end
    end

    def clickhouse_batch(store, cursor, ingested_until)
      scope = store.events(force_from: true, extra_columns: %w[enriched_at])
      scope = scope.where("enriched_at <= ?", clickhouse_time(ingested_until)) if ingested_until

      if cursor
        timestamp = clickhouse_time(cursor.timestamp)
        scope = scope.where("timestamp > ? OR (timestamp = ? AND transaction_id > ?)", timestamp, timestamp, cursor.transaction_id)
      end

      scope = scope.reorder(Arel.sql("timestamp ASC, transaction_id ASC")).limit(BATCH_SIZE)
      Events::Stores::Utils::ClickhouseConnection.with_retry { scope.to_a }
    end

    def postgres_batch(store, cursor, ingested_until)
      scope = store.events(force_from: true)
      scope = scope.where("events.created_at <= ?", ingested_until) if ingested_until

      if cursor
        scope = scope.where("(events.timestamp, events.created_at, events.id) > (?, ?, ?::uuid)", cursor.timestamp, cursor.created_at, cursor.id)
      end

      scope.reorder(timestamp: :asc, created_at: :asc, id: :asc).limit(BATCH_SIZE).to_a
    end

    # A microsecond literal: the ClickHouse adapter quotes a Time to the whole second.
    def clickhouse_time(time)
      time.utc.strftime("%Y-%m-%d %H:%M:%S.%6N")
    end

    def events_store(code, from:, to:)
      Events::Stores::StoreFactory.new_instance(
        organization:,
        billing_context: Billing::Context.from(contract:),
        boundaries: {from_datetime: from, to_datetime: to},
        code:
      )
    end

    # One query per batch. An event is skipped when a terminated contract with the same external
    # id billed it, which the dedup of Events::PayInAdvanceService does not see, or when every card
    # of this contract on its metric did. Events::PayInAdvanceService checks the others card by card.
    def billed_transaction_ids(code, events)
      card_ids = card_ids_by_code.fetch(code)
      terminated_card_ids = terminated_cards.filter_map { |id, _contract_id, card_code| id if card_code == code }

      Fee.where(
        organization:,
        pay_in_advance_event_transaction_id: events.map(&:transaction_id),
        contract_rate_card_id: card_ids + terminated_card_ids
      )
        .pluck(:pay_in_advance_event_transaction_id, :contract_rate_card_id)
        .group_by(&:first)
        .filter_map do |transaction_id, fees|
          billed_card_ids = fees.map(&:last)
          transaction_id if billed_card_ids.intersect?(terminated_card_ids) || (card_ids - billed_card_ids).empty?
        end
        .to_set
    end

    # A terminated contract with the same external id billed the events of its metrics up to its
    # end, in arrears or in advance, so the replay of those metrics starts after it.
    def replay_from(code)
      contract_ids = terminated_cards.filter_map { |_id, contract_id, card_code| contract_id if card_code == code }
      ends = terminated_contracts.select { contract_ids.include?(it.id) }.map(&:billing_ends_at)

      [contract.started_at, *ends].compact.max
    end

    def terminated_contracts
      @terminated_contracts ||= organization.contracts.terminated
        .where(external_id: contract.external_id)
        .where.not(id: contract.id)
        .to_a
    end

    # [card id, contract id, metric code] for their cards, discarded or not. Joined by hand, as an
    # association join would leave out a discarded rate card, product or metric.
    def terminated_cards
      @terminated_cards ||= ContractRateCard.with_discarded
        .where(contract_id: terminated_contracts.map(&:id))
        .joins("INNER JOIN rate_cards ON rate_cards.id = contract_rate_cards.rate_card_id")
        .joins("INNER JOIN products ON products.id = rate_cards.product_id")
        .joins("INNER JOIN billable_metrics ON billable_metrics.id = products.billable_metric_id")
        .pluck("contract_rate_cards.id", "contract_rate_cards.contract_id", "billable_metrics.code")
    end
  end
end
