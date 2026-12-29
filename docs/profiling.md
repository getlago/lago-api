# Profiling

## Overview

In development environment, we can use [Vernier](https://github.com/jhawthorn/vernier) to profile the execution of Sidekiq jobs.

## Configuration

To enable profiling, set the `SIDEKIQ_PROFILING_ENABLED` environment variable to `true` in your `.env` file.

```bash
# lago/.env.development
SIDEKIQ_PROFILING_ENABLED=true
```

Then restart the worker process:

```bash
lago down api-worker
lago up -d api-worker
```

## Profiling jobs

Once the worker process is restarted, all jobs with be profiled. The profiling results will be saved in the `tmp/profiling` directory with the following format: `tmp/profiling/{job_class}/{timestamp}-{job_id}.json`.

## Profiling results

The profiling results are in JSON format and can be analyzed using the [`profile-viewer`](https://rubygems.org/gems/profile-viewer) gem.

First install the gem:

```bash
gem install profile-viewer
```

Then open the profiling result in your browser:

```bash
profile-viewer tmp/profiling/WalletTransactions::CreateJob/2025-11-19T15:25:18+00:00-9c5e70f60126f7248c8e224b.json
```

## Recommendations

When profiling, it is recommended to disable class reloading in the `config/environment/development.rb` file to avoid unnecessary slowdowns and noises in the profiling results:

```ruby
# lago-api/config/environment/development.rb
config.enable_reloading = false
```

Then restart the worker process.

## Profiling specs

Profile one category locally with ClickHouse enabled:

```bash
lago exec api ci/profile_specs.sh requests
```

The categories are `requests`, `graphql-mutations`, `services`, `models`, `serializers`, `scenarios`, `jobs`, `graphql` (GraphQL specs except mutations), and `other` (remaining directories and top-level specs). Manual integrations and opt-in `billing_scale` examples are excluded.

For `jobs`, set `LAGO_DISABLE_SEGMENT=false` to load the stub analytics client and use a fresh Redis database for uniqueness locks. For `other`, set `LAGO_KAFKA_REALTIME_USAGE_TRIGGERS_TOPIC=realtime_usage_triggers`, `LAGO_KAFKA_REALTIME_CONTRACT_USAGE_TRIGGERS_TOPIC=realtime_contract_usage_triggers` and `LAGO_REALTIME_USAGE_ALERTS_ENABLED=true` to load both consumer groups.

Find `summary.txt` and the detailed reports under `tmp/test_prof/<category>/`. The script saves available reports even when specs fail and returns a nonzero exit status on failure.

- In `test-prof.txt`, start with RSpecDissect's slowest groups by setup time. For repeated immutable setup, try `let_it_be` in transactional groups. Avoid sharing fixtures in threaded or `transaction: false` groups.
- Compare FactoryProf's `total` and `top-level` columns. A large gap means factories created many records through associations. Try `create_default` when they can reuse the same record, keeping distinct tenants explicit.
- EventProf ranks groups by SQL, factory calls and job execution time. `factory_bot.run_factory` includes builds and nested calls, so use FactoryProf's top-level time for total factory creation cost. Event times overlap: a job can execute SQL or another job.
- `cpu.txt` lists the top 30 StackProf frames. To inspect callers of a hot method, run `lago exec api bundle exec stackprof tmp/test_prof/requests/cpu.dump --method 'Class#method'` with the method from the report.

Confirm improvements with an unprofiled run of the same examples. Profiling adds overhead, and category durations do not predict the elapsed time of the parallel PR workflow.
