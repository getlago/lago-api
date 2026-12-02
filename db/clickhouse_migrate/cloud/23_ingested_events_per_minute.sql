CREATE TABLE default.ingested_events_per_minute
(
    `organization_id` String,
    `minute` DateTime,
    `events` UInt64
)
ENGINE = SharedSummingMergeTree('/clickhouse/tables/{uuid}/{shard}', '{replica}')
ORDER BY (minute, organization_id)
TTL minute + toIntervalDay(30)
SETTINGS index_granularity = 8192
