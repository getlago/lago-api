# Code review

Read the PR description first, then check the code against it, against `AGENTS.md` and against the topic files of what it touches.

- **Important** means it breaks behaviour, leaks data or blocks a rollback: a query not scoped to the organization, money as `Float` or rounded too early, a breaking change to the REST API, webhooks or GraphQL schema, a migration that locks a large table, a changed job signature. Naming and refactoring are nits at most.
- Do not report what CI enforces: RuboCop, `db/structure.sql`, `schema.graphql`, `schema.json`, model annotations.
- A claim about behaviour cites the `file:line` that shows it, not a guess from a method name.
- On a later review of the same PR, report only important findings on the new commits.

Also check:

- **Callers outside the diff.** Every caller of a changed method still gets what it expects: the return value, the default, the raised error.
- **Existing data.** The first run of the new code on rows written before it (defaults, `NULL`s, old enum values) works, or the PR adds a backfill or a guard.
- **Concurrency.** The same request sent twice, two writers on one record, a job running during the change. A uniqueness or ordering guarantee rests on a lock or a unique index, not on a check before the write.
- **Announced state.** For state that was sent outside (a webhook, a triggered alert, a balance shown), every event that changes its inputs has a path, both into and out of the state: configuration edits, deletion of the parent, time boundaries.
- **Errors.** A rescue catches the narrowest exception the code raises, and a spec covers it.
- **Tests.** Every new public method and branch has a spec, and the specs follow `specs.md`.
- **Cache keys.** When a cached value changes shape or meaning, its cache key changes in the same PR, and the PR says the cache is rebuilt once.
- **Large data.** A new or changed query on a table that grows with usage (events, fees, invoices, wallet transactions) has an index that serves it. Check the plan on a large dataset when unsure.
- **Sign-in and permissions.** A change to sign-in, tokens or permissions covers every sign-in path (password, Google, Okta, Entra ID) and both the REST and GraphQL APIs, and logs no email, token or request body.
- **Rules of this file.** A new violation of a rule of `AGENTS.md` or a topic file is a finding, and so is a change that makes one wrong without updating it.
- **Self-contained diff.** The code does not reference a class, constant or column that neither the diff nor `main` has.
