CREATE MATERIALIZED VIEW default.ingested_product_events_per_minute_mv TO default.ingested_events_per_minute
(
    `organization_id` String,
    `minute` DateTime,
    `events` UInt64
)
AS SELECT
    organization_id,
    toStartOfMinute(now()) AS minute,
    count() AS events
FROM default.product_events_raw
GROUP BY organization_id
