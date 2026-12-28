# From zero to a working phylactery

This is the exact path that produced a working, empty phylactery on PostgreSQL 18.3 / pgvector 0.8.2.
Every step was executed; every failure recorded here is a failure that actually happened.

Two things are easy to get wrong, and both cost time:

1. `migrations/` alone does not build a database. Files `0001..0011` are evolutions — they `ALTER`
   tables that already exist. Without `0000_base.sql` there is nothing to alter, and the whole
   directory fails or silently does nothing.
2. `CREATE EXTENSION vector` needs superuser. The memory role will never get it. This is a separate,
   privileged step that happens before anything else.

---

## 0. Requirements

- PostgreSQL 13 or newer (tested on 18.3)
- `pgvector` available for install (`SELECT * FROM pg_available_extensions WHERE name = 'vector';`)
- `pg_trgm` (ships with PostgreSQL, no extra install)
- A built binary: `cargo build --release` produces `target/release/phylactery-mcp`
- An embedding endpoint (Ollama by default) for anything that writes vectors

## 1. Create the role and the database

The owner of the database is the role the server will connect as. One role, full rights on its own
database, nothing else.

```sh
psql -d postgres -c "CREATE ROLE cha0s_agent LOGIN PASSWORD '<password>'"
psql -d postgres -c "CREATE DATABASE agent OWNER cha0s_agent ENCODING 'UTF8'"
```

Do not grant `SUPERUSER` and do not grant `CREATEDB`. Neither is needed after step 2.

## 2. Extensions — superuser, once

This is the only step that requires a superuser, and it is the one step the memory role cannot do.

```sh
psql -d agent -c "CREATE EXTENSION IF NOT EXISTS vector"
psql -d agent -c "CREATE EXTENSION IF NOT EXISTS pg_trgm"
```

The extension installs into the first schema of the connecting user's `search_path` — normally
`public`. Keep it there: the schema file references `vector(768)` unqualified.

## 3. Schema — base first, then every evolution

`0000_base.sql` creates the four circuits, the knowledge graph, the revisions table, the identity
trigger and the `memory_map` view. It seeds `alembic_version` with the revision it corresponds to.
It is idempotent.

```sh
psql -U cha0s_agent -d agent -v ON_ERROR_STOP=1 -f migrations/0000_base.sql
```

Then the evolutions, in sorted order. Prefer the server's own tool — it reads `migrations/`,
sorts it, applies every file, and reports the revision:

```
migrate {}
```

`migrate` needs `PHYLACTERY_ADMIN_DSN`. By hand, the equivalent is:

```sh
for f in migrations/000[1-9]*.sql migrations/001*.sql; do
  psql -U cha0s_agent -d agent -v ON_ERROR_STOP=1 -f "$f"
done
```

Every file opens its own `BEGIN`/`COMMIT` and every statement is guarded. Re-running the whole
directory is safe and produces only `NOTICE ... already exists, skipping`. That is by design:
a half-applied schema can be finished by running everything again.

After this step `alembic_version` must read the newest revision:

```sh
psql -U cha0s_agent -d agent -c "SELECT version_num FROM alembic_version"
```

## 4. Point the server at it

Two DSNs, one database. They are different connections with different jobs, and both must be set:

- `PHYLACTERY_DSN` — the memory role. Reads and writes rows.
- `PHYLACTERY_ADMIN_DSN` — the operator role. Creates schemas, triggers, constraints; dumps and
  restores backups. DDL is refused without it.

```sh
export PHYLACTERY_DSN="postgresql://cha0s_agent:<password>@localhost:5432/agent"
export PHYLACTERY_ADMIN_DSN="postgresql://cha0s_agent:<password>@localhost:5432/agent"
export PHYLACTERY_AGENT_ID="agent"
```

A single role may serve both when it owns the database — that is what step 1 gives you. A stricter
split is possible: create `phylactery_rw` and `phylactery_ro`, and `0000_base.sql` grants them their
rights automatically if they exist.

In an IDE-managed deployment the same values live in settings under
`agent.databases.phylactery` (`dsn`, `admin_dsn`, `schema`) and in
`context_servers.phylactery.env`.

## 5. Verify

```
doctor {}
stats {}
```

- `doctor` must report `OK` for DSN, dimension, pool, HNSW and alembic. `WARN` on Ollama means the
  database is fine and embeddings are not yet reachable — writes will store rows without vectors.
- `stats` must show four circuits at zero and the expected revision.

A write probe, then a rollback, proves the role can work without leaving a row behind:

```sh
psql -U cha0s_agent -d agent -c "BEGIN" \
  -c "INSERT INTO memories(agent_id,memory_type,content) VALUES ('agent','semantic','probe')" \
  -c "ROLLBACK"
```

## 6. First backup

```
backup {"verify": true}
```

Verification restores the dump into a scratch database (`phylactery_verify`) and compares counts.
It needs `PHYLACTERY_ADMIN_DSN` plus permission to `DROP DATABASE` / `CREATE DATABASE` — the same
role, if it owns the database and has `CREATEDB`. Without `CREATEDB` the backup is still written;
only `verify` reports `skipped: no admin dsn`.

---

## What not to do

- **Do not clone the schema from another live phylactery** unless you are rebuilding a copy of that
  exact database. The old test script `scripts/prepare_test_db.sh` does this on purpose, for
  disposable test databases. It is not an install procedure: it copies someone else's structure,
  including whatever drift their history accumulated, and it leaves you without a documented base.
- **Do not run `migrate` without `0000_base.sql`.** On an empty database the numbered files have
  nothing to alter. The result looks like success and leaves you with no circuits.
- **Do not grant `SUPERUSER` to make step 2 pass.** Extensions are a one-time privileged action;
  the memory role does not need the privilege afterwards.
- **Do not put the password in shell history.** Use a `.pgpass` entry or an env file that is not
  committed. The DSN ends up in `context_servers.phylactery.env` either way — that file must be
  treated as a secret.

## Layout of a finished phylactery

| Object | Rows | Purpose |
| --- | --- | --- |
| `memories` | circuit 1 | semantic, identity, lesson, experience, unverified |
| `self_reflections` | circuit 2 | diary |
| `causal_lessons` | circuit 3 | change → because |
| `mind_events` | circuit 4 | the mind log |
| `entities` | graph | resolved entities, agent-scoped |
| `knowledge_graph` | graph | triples with evidence and validity |
| `memory_revisions` | audit | every rewrite, patch, merge, forget |
| `phylactery_backups` | ops | backup registry with checksums |
| `phylactery_runs` | ops | one row per tool invocation |
| `alembic_version` | ops | schema revision |
| `memory_map` | view | one reading surface over the four circuits |

Isolation between agents is logical: every table carries `agent_id` and every query filters on it.
One database can hold several phylacteries; one phylactery can also own a database outright, which
is the cleaner boundary when the agents are not meant to share a failure domain.
