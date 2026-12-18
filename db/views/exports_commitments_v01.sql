SELECT
    c.organization_id,
    c.id AS lago_id,
    c.plan_id AS lago_plan_id,
    -- Keep in sync with Commitment::COMMITMENT_TYPES: an unmapped type exports NULL.
    CASE c.commitment_type
        WHEN 0 THEN 'minimum_commitment'
    END AS commitment_type,
    c.amount_cents,
    c.invoice_display_name,
    c.created_at,
    c.updated_at
FROM commitments AS c;
