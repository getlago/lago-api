# Scheduler, calendar and phase-copy candidates

Neither tested prototype improved annual billing wall time in this cohort.
Both were removed. Phase copying needed no production change. The fee-save
sequence and tax audit history remain unchanged.

## Annual measurements

Baseline application: `f349886ca63f0d01ff81d487be7637406bb2233e`.
Each candidate was overlaid independently on that baseline. All variants used
the same scenario, SQL/GC counters and job-duration instrumentation.

One contract, 30 fixed cards, 365 daily prices per card, twelve monthly arrears
cycles, UTC, USD, one unit, consolidated invoices, no applicable taxes.
Every run verified 10,950 fees, 360 completed operations, 12 finalized invoices,
amounts, coverage, rate attribution and clock continuation.

Three unprofiled runs per variant, interleaved baseline → scheduler → calendar.
Times sum the twelve clock → schedule → process actions, excluding fixture
setup, creation, activation, assertions and Rails boot.

| Metric | Baseline | Organization preload | Same-cycle reuse |
|---|---:|---:|---:|
| Individual wall times, seconds | 38.039 / 38.547 / 38.522 | 39.210 / 38.994 / 41.460 | 38.878 / 39.031 / 40.024 |
| Median wall time, seconds | 38.522 | 39.210 | 39.031 |
| SQL statements, every run | 25,932 | 25,584 | 25,932 |
| Organization SELECTs, every run | 396 | 48 | 396 |
| Median allocated Ruby objects | 58,981,284 | 58,860,842 | 58,639,514 |
| Median ScheduleJob wall time, seconds | 8.985 | 9.152 | 8.888 |
| Median ProcessJob wall time, seconds | 29.391 | 30.313 | 30.069 |

Job times cover twelve calls per class per year. They are inclusive wall
durations, not CPU self-time; independently calculated medians need not sum
to the overall median.

Both candidate wall-time ranges were slower than baseline in this sample.
This does not establish a general slowdown: order effects, JIT, GC and local
contention were not independently controlled. It does establish that these
measurements do not justify an annual billing speedup claim. Do not compare
absolute times with earlier benchmark cohorts as if the difference were a gain.

## Candidate decisions

**3. Scheduler organization preload — removed.** Adding `:organization` to
the existing card preload eliminated 348 SELECTs per year but did not improve
the annual or scheduling median. The focused three-card regression failed
before the patch (three reads instead of one), then all 33 scheduler examples
passed.

**4. Same-cycle reuse — removed.** Returning the current cycle for timestamps
inside its half-open bounds greatly helped repeated lookups on one schedule:

| 21,900 checked selections per run | Baseline | Same-cycle reuse |
|---|---:|---:|
| Individual wall times, seconds | 4.291 / 3.685 / 3.548 | 0.203 / 0.183 / 0.178 |
| Median wall time, seconds | 3.685 | 0.183 |
| Median allocated Ruby objects | 21,401,373 | 832,413 |

This approximately 20× isolated gain did not transfer to annual billing.
The performance regression failed without the guard; all 250 focused
cycle-walker, schedule, calendar and interval examples passed with it, including
boundary, reverse, DST, termination and nil-restart cases.

**5. Phase copying — unchanged.** An uncached materialization probe measured
zero parent-card reloads when copying two phases and one override.
`ParentPresenceValidator#parent_present?` already short-circuits on a populated
foreign key. The copy issued two phase INSERTs, one override INSERT, three
phase uniqueness checks and one card uniqueness check. Audit-create and invalid
source rollback checks passed; the full materialization file passed 15 examples.
No activation timing gain was claimed and no redundant parent assignment was
added. The exploratory tests were removed with the rejected prototypes.

## Evidence and reproduction

[Measurements](measurements.json) retain each run, source hashes, commands,
monthly counters and job durations. [Run logs](runs.txt.gz) retain all six
lookup and nine annual command results. [Verification](verification.json)
records final-state checks and artifact hashes. Host paths in the log hash
manifests are normalized to `/benchmark-source`. The outer annual launcher exited 127
after the nine successful container commands; its cause was not established.
All nine individual RSpec commands exited 0 with one example, zero failures
and no outside-example errors. All six lookup commands exited 0.

The rejected patches are retained only as data:
[organization preload](scheduler.patch) and [same-cycle reuse](calendar.patch).
Use a disposable checkout of the baseline, copy the current annual scenario
into it, and apply only the patch being measured. Do not apply both.

```sh
# In the disposable baseline checkout, with container env/keys available:
git apply /path/to/rejected-candidates/scheduler.patch # or calendar.patch
lago exec -T -w /app/<checkout-relative-path> api env \
  -u CONTRACT_PROFILE_DIR -u PROFILE_OUTPUT \
  LAGO_DISABLE_SCHEMA_DUMP=true ANNOTATERB_SKIP_ON_DB_TASKS=true \
  PROFILE_CONTRACT_BILLING=1 bundle exec rspec \
  spec/scenarios/billing_segments/contract_billing_at_scale_spec.rb \
  --example 'invoices every daily window'
```

For isolated lookup timing, use the same container/environment prefix with
`RAILS_ENV=test bundle exec ruby dev/profiling/contract_billing/schedule_workload.rb`.
Run serially with exclusive test-database access. Repeat three interleaved
rounds, restoring baseline application sources between candidates. Source and
common harness SHA-256 values are in the measurements.

No combined run, new Vernier captures, production RSS, multiple-contract load
or production billing-window validation was performed for these candidates.
Earlier retained-change profiles remain in the parent benchmark reports.
