# Per-fee tax probes and fee-save lifecycle

## Probe-only change

Load the applied-tax association while each fixed fee is still new. It is empty
without a database read at that point. The later tax guard can then use it
without an existence query after the first insert.

The initial fee save, tax persistence, post-tax fee save, invoice reload and
totals pass are unchanged. Existing fees and metered billing keep their existing
paths.

## Annual workload

One contract, 30 fixed cards, 365 daily prices per card, twelve monthly arrears
cycles, USD, UTC, one unit, consolidated invoices and no applicable taxes.
Every run verifies 10,950 fees, 360 completed operations, 12 finalized invoices,
exact amounts, rate attribution, coverage and clock continuation.

The baseline application is commit `6c78c0e02da2cc5cf63eb200be7c96c58f9ba9b4`.
Both variants use the same scenario and SQL/GC counters. Three unprofiled runs
were performed per variant, followed by a separate Vernier capture. Timings sum
only the twelve clock → schedule → process actions, excluding setup, API
creation, activation, assertions and Rails boot.

| Metric | Baseline | Probe removed |
|---|---:|---:|
| Median wall time | 45.327 s | 44.118 s |
| Individual wall times | 44.059 / 45.327 / 49.281 s | 47.580 / 44.118 / 41.811 s |
| SQL statements, every run | 36,882 | 25,932 |
| Applied-tax SELECTs, every run | 10,962 | 12 |
| Fee INSERTs, every run | 10,950 | 10,950 |
| Fee UPDATEs, every run | 0 | 0 |
| Median allocated Ruby objects | 61,106,659 | 58,981,312 |

The change eliminates **10,950 SELECTs**, or **29.7%** of the remaining SQL.
Wall-time samples overlap; the small median difference does not establish a
reliable wall-time speedup. Individual monthly measurements are retained in
[baseline measurements](baseline-measurements.json) and
[probe-only measurements](probe-measurements.json).

## Flamegraphs

| Baseline | Probe removed |
|---|---|
| ![Baseline January billing](baseline.png) | ![January billing without per-fee probes](probe.png) |

Full Vernier profiles: [baseline](baseline.json.gz) · [probe removed](probe.json.gz).

The figures show January's 930 fees, not the full year's elapsed time. Settings
match the original comparison: Vernier 1.10.1, 1,000 µs wall sampling, allocation
sampling disabled. Application-only figures fold framework/native frames into
their caller without dropping sample weight; raw profiles retain every frame
and captured thread. Widths are normalized independently and include waits.

## Fee-save lifecycle

The lifecycle remains audit-preserving. Moving local taxes before the first
fee save would change the zero-value PaperTrail create
followed by a final-value update; reordering would replace those with a single
final-value create and change child-validation error translation.

No lifecycle reorder, skipped validation, skipped callback, bulk write or partial
invoice-fee cache was introduced. In the annual taxless workload, there are
already no fee UPDATEs to remove. Save invocations must not be counted as SQL
writes. The local-tax case is measured separately with versioning enabled.

For three daily fixed fees of $10 each with a 10% local tax:

| Observed lifecycle work | Count |
|---|---:|
| Fee provenance validations | 9 |
| Fee INSERTs / UPDATEs | 3 / 3 |
| Applied-tax INSERTs / UPDATEs | 3 / 3 |
| Applied-tax audit events | 6 |

Each tax retained exactly one create and one update. Reifying the update yielded
zero cents; the persisted value was 100 cents, with precise tax amount 100 and
the expected tax code. The invoice total was 3,300 cents. These are retained
lifecycle costs, not a second optimization or a claimed saving.

Verification: 211 focused examples passed, along with the full-size concurrent
first-cycle scenario (930 exact fees). The probe regression failed before the
change and passed afterward. RuboCop passed for the three changed Ruby files.

## Reproduce

Use the existing annual scenario with `PROFILE_CONTRACT_BILLING=1`. It reports
per-table fee SQL counts in addition to the earlier SQL/GC metrics:
copy this same updated scenario into the baseline snapshot without copying the
application change.

```sh
lago exec api env \
  LAGO_DISABLE_SCHEMA_DUMP=true ANNOTATERB_SKIP_ON_DB_TASKS=true \
  PROFILE_CONTRACT_BILLING=1 \
  bundle exec rspec spec/scenarios/billing_segments/contract_billing_at_scale_spec.rb \
  --example 'invoices every daily window'
```

Add the correct `-T -w /app/<checkout-relative-path>` after `exec` for a worktree.
Use the `api` container only and do not share the test database with another run.
Repeat three times on each application state. Set `CONTRACT_PROFILE_DIR` to
capture Vernier separately; omit it for the timing runs. This is a local
synthetic comparison, not a production SLA or multiple-contract load result.

To print the separate taxed lifecycle counters:

```sh
lago exec api env \
  LAGO_DISABLE_SCHEMA_DUMP=true ANNOTATERB_SKIP_ON_DB_TASKS=true \
  PROFILE_FEE_LIFECYCLE=1 \
  bundle exec rspec spec/services/billing_operations/compute_invoice_service_spec.rb \
  --example 'keeps the zero-create and final-update applied-tax audit history'
```
