SELECT
    c.organization_id,
    c.id AS lago_id,
    c.plan_id AS lago_plan_id,
    -- Keep in sync with Commitment::COMMITMENT_TYPES: an unmapped type exports NULL.
    CASE c.commitment_type
        WHEN 0 THEN 'minimum_commitment'
    END AS commitment_type,
    c.amount_cents,
    p.amount_currency,
    c.invoice_display_name,
    c.created_at,
    -- The currency comes from the plan, so a plan update must resync its commitment.
    GREATEST(c.updated_at, p.updated_at) AS updated_at
FROM commitments AS c
INNER JOIN plans AS p ON p.id = c.plan_id;
