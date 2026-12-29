SELECT
    ct.organization_id,
    ct.id AS lago_id,
    ct.commitment_id AS lago_commitment_id,
    ct.tax_id AS lago_tax_id,
    ct.created_at,
    ct.updated_at
FROM commitments_taxes AS ct;
