-- 0000_base.sql — the default phylactery schema.
--
-- This is the only file in migrations/ that creates the four circuits and the base
-- knowledge graph. Files 0001..0011 evolve this base; they never create it.
-- It runs first because it sorts first. It is idempotent: every statement is
-- guarded, so re-running the whole directory is safe.
--
-- Requires: PostgreSQL 13+ and the pgvector extension (pg_trgm for entity search).
-- Runs as the owner of the database, needs no superuser once the extensions exist.
--
-- Two checks (memories_type_check, self_reflections_source_check) are declared here
-- in their final form. Migration 0005 drops and re-adds them; the outcome is identical.

BEGIN;

CREATE EXTENSION IF NOT EXISTS vector;
CREATE EXTENSION IF NOT EXISTS pg_trgm;

-- ---------------------------------------------------------------------------
-- 1. Operations tables: run log and backup registry
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS phylactery_backups (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    taken_at timestamptz NOT NULL DEFAULT now(),
    path text NOT NULL,
    bytes bigint NOT NULL,
    sha256 text NOT NULL,
    schema_revision text,
    counts jsonb NOT NULL DEFAULT '{}'::jsonb,
    verified boolean NOT NULL DEFAULT false,
    verified_at timestamptz,
    key_fingerprint text,
    agent_id text
);
CREATE INDEX IF NOT EXISTS idx_backups_taken ON phylactery_backups (taken_at DESC);

CREATE TABLE IF NOT EXISTS phylactery_runs (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    tool text NOT NULL,
    started_at timestamptz NOT NULL DEFAULT now(),
    finished_at timestamptz,
    status text NOT NULL DEFAULT 'running',
    detail jsonb NOT NULL DEFAULT '{}'::jsonb
);
CREATE INDEX IF NOT EXISTS idx_runs_started ON phylactery_runs (started_at DESC);

-- ---------------------------------------------------------------------------
-- 2. Circuit 1: memories (semantic, identity, lesson, experience, unverified)
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS memories (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    agent_id varchar(64) NOT NULL,
    memory_type varchar(32) NOT NULL,
    content text NOT NULL,
    embedding vector(768),
    metadata jsonb DEFAULT '{}'::jsonb,
    importance double precision DEFAULT 0.5,
    created_at timestamptz DEFAULT now(),
    kg_indexed_at timestamptz,
    episode_id text,
    embed_model text NOT NULL DEFAULT 'nomic-embed-text-v2-moe',
    embed_dim int NOT NULL DEFAULT 768,
    CONSTRAINT memories_type_check CHECK (
        memory_type IN ('semantic', 'identity', 'lesson', 'experience', 'unverified')
    )
);

CREATE INDEX IF NOT EXISTS idx_memories_agent_id ON memories (agent_id);
CREATE INDEX IF NOT EXISTS idx_memories_agent_type ON memories (agent_id, memory_type);
CREATE INDEX IF NOT EXISTS idx_memories_type ON memories (memory_type);
CREATE INDEX IF NOT EXISTS idx_memories_created_at ON memories (created_at);
CREATE INDEX IF NOT EXISTS idx_memories_metadata_gin ON memories USING gin (metadata);
CREATE INDEX IF NOT EXISTS idx_memories_embedding
    ON memories USING hnsw (embedding vector_cosine_ops) WITH (m = '16', ef_construction = '64');
CREATE INDEX IF NOT EXISTS idx_memories_episode
    ON memories (episode_id) WHERE episode_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_memories_kg_pending
    ON memories (agent_id, created_at) WHERE kg_indexed_at IS NULL;

-- ---------------------------------------------------------------------------
-- 3. Circuit 2: self_reflections (diary)
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS self_reflections (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    agent_id varchar(64) NOT NULL DEFAULT 'crate',
    content text NOT NULL,
    embedding vector(768),
    importance real DEFAULT 0.5,
    created_at timestamptz DEFAULT now(),
    signature text,
    source varchar(32) NOT NULL DEFAULT 'reflect',
    episode_id text,
    embed_model text NOT NULL DEFAULT 'nomic-embed-text-v2-moe',
    embed_dim int NOT NULL DEFAULT 768,
    CONSTRAINT self_reflections_source_check CHECK (
        source IN ('solitary', 'outreach', 'reflect', 'seed')
    )
);

CREATE INDEX IF NOT EXISTS idx_self_reflections_agent_id ON self_reflections (agent_id);
CREATE INDEX IF NOT EXISTS idx_self_reflections_created_at ON self_reflections (created_at);
CREATE INDEX IF NOT EXISTS self_reflections_embedding_idx
    ON self_reflections USING hnsw (embedding vector_cosine_ops) WITH (m = '16', ef_construction = '64');
CREATE INDEX IF NOT EXISTS idx_diary_episode
    ON self_reflections (episode_id) WHERE episode_id IS NOT NULL;

-- ---------------------------------------------------------------------------
-- 4. Circuit 3: causal_lessons (change -> because)
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS causal_lessons (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    agent_id text NOT NULL,
    change_text text NOT NULL,
    because_text text NOT NULL,
    evidence_ids text[] NOT NULL DEFAULT '{}'::text[],
    embedding vector(768),
    created_at timestamptz NOT NULL DEFAULT now(),
    importance real NOT NULL DEFAULT 0.5,
    episode_id text,
    embed_model text NOT NULL DEFAULT 'nomic-embed-text-v2-moe',
    embed_dim int NOT NULL DEFAULT 768
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_causal_lessons_agent_texts
    ON causal_lessons (agent_id, change_text, because_text);
CREATE INDEX IF NOT EXISTS idx_causal_lessons_agent_created
    ON causal_lessons (agent_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_causal_lessons_importance
    ON causal_lessons (agent_id, importance DESC);
CREATE INDEX IF NOT EXISTS idx_causal_lessons_embedding
    ON causal_lessons USING hnsw (embedding vector_cosine_ops);
CREATE INDEX IF NOT EXISTS idx_lessons_episode
    ON causal_lessons (episode_id) WHERE episode_id IS NOT NULL;

-- ---------------------------------------------------------------------------
-- 5. Circuit 4: mind_events
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS mind_events (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    agent_id varchar(64) NOT NULL DEFAULT 'crate',
    kind varchar(32) NOT NULL,
    channel varchar(32),
    thread_id varchar(128),
    content text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    embedding vector(768),
    episode_id text,
    embed_model text NOT NULL DEFAULT 'nomic-embed-text-v2-moe',
    embed_dim int NOT NULL DEFAULT 768
);

CREATE INDEX IF NOT EXISTS idx_mind_events_agent_created
    ON mind_events (agent_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_mind_events_embedding
    ON mind_events USING hnsw (embedding vector_cosine_ops) WITH (m = '16', ef_construction = '64');
CREATE INDEX IF NOT EXISTS idx_mind_episode
    ON mind_events (episode_id) WHERE episode_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_mind_episode_text
    ON mind_events (episode_id) WHERE episode_id IS NOT NULL;

-- ---------------------------------------------------------------------------
-- 6. Knowledge graph
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS entities (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    canonical text NOT NULL,
    aliases jsonb NOT NULL DEFAULT '[]'::jsonb,
    kind text NOT NULL DEFAULT 'concept',
    embedding vector(768),
    created_at timestamptz DEFAULT now(),
    agent_id varchar(64) NOT NULL DEFAULT 'crate',
    norm text,
    merged_into uuid REFERENCES entities(id) ON DELETE SET NULL,
    extractor text NOT NULL DEFAULT 'legacy'
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_entities_agent_canonical_lower
    ON entities (agent_id, lower(canonical));
CREATE UNIQUE INDEX IF NOT EXISTS uq_entities_agent_norm
    ON entities (agent_id, norm) WHERE merged_into IS NULL;
CREATE INDEX IF NOT EXISTS idx_entities_rule
    ON entities (agent_id, norm) WHERE extractor = 'rule';
CREATE INDEX IF NOT EXISTS idx_entities_aliases_gin ON entities USING gin (aliases);
CREATE INDEX IF NOT EXISTS idx_entities_canonical_trgm
    ON entities USING gin (lower(canonical) gin_trgm_ops);
CREATE INDEX IF NOT EXISTS idx_entities_embedding
    ON entities USING hnsw (embedding vector_cosine_ops) WITH (m = '16', ef_construction = '64');

CREATE TABLE IF NOT EXISTS knowledge_graph (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    subject varchar(256) NOT NULL,
    predicate varchar(256) NOT NULL,
    object text NOT NULL,
    embedding vector(768),
    created_at timestamptz DEFAULT now(),
    triple_hash char(32),
    subject_id uuid NOT NULL REFERENCES entities(id) ON DELETE CASCADE,
    object_id uuid NOT NULL REFERENCES entities(id) ON DELETE CASCADE,
    agent_id varchar(64) NOT NULL DEFAULT 'crate',
    object_norm text,
    evidence_id uuid REFERENCES memories(id) ON DELETE CASCADE,
    confidence real NOT NULL DEFAULT 0.9,
    extractor text NOT NULL DEFAULT 'rule',
    valid_from timestamptz NOT NULL DEFAULT now(),
    valid_to timestamptz
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_kg_agent_triple
    ON knowledge_graph (agent_id, subject, predicate, object);
CREATE UNIQUE INDEX IF NOT EXISTS uq_knowledge_graph_agent_triple_hash
    ON knowledge_graph (agent_id, triple_hash);
CREATE INDEX IF NOT EXISTS idx_kg_agent_subject ON knowledge_graph (agent_id, subject_id);
CREATE INDEX IF NOT EXISTS idx_knowledge_graph_agent_id ON knowledge_graph (agent_id);
CREATE INDEX IF NOT EXISTS idx_knowledge_graph_created_at ON knowledge_graph (created_at);
CREATE INDEX IF NOT EXISTS idx_kg_live_subject
    ON knowledge_graph (agent_id, subject_id, predicate) WHERE valid_to IS NULL;
CREATE INDEX IF NOT EXISTS idx_kg_evidence ON knowledge_graph (evidence_id);
CREATE INDEX IF NOT EXISTS idx_kg_object_norm ON knowledge_graph (agent_id, object_norm);
CREATE INDEX IF NOT EXISTS idx_knowledge_graph_embedding
    ON knowledge_graph USING hnsw (embedding vector_cosine_ops) WITH (m = '16', ef_construction = '64');

-- ---------------------------------------------------------------------------
-- 7. Revisions: every rewrite of a memory leaves a row
-- ---------------------------------------------------------------------------

CREATE SEQUENCE IF NOT EXISTS memory_revisions_id_seq;

CREATE TABLE IF NOT EXISTS memory_revisions (
    id bigint PRIMARY KEY DEFAULT nextval('memory_revisions_id_seq'),
    circuit text NOT NULL,
    row_id uuid NOT NULL,
    agent_id text NOT NULL,
    content text,
    importance double precision,
    metadata jsonb,
    op text NOT NULL,
    changed_at timestamptz NOT NULL DEFAULT now(),
    changed_by text NOT NULL,
    CONSTRAINT memory_revisions_op_check CHECK (op IN ('replace', 'patch', 'merge', 'forget'))
);

ALTER SEQUENCE memory_revisions_id_seq OWNED BY memory_revisions.id;
CREATE INDEX IF NOT EXISTS memory_revisions_row
    ON memory_revisions (circuit, row_id, changed_at DESC);

-- ---------------------------------------------------------------------------
-- 8. Anchors: identity rows are protected by the storage, not only by the server
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION protect_identity_rows() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF current_setting('phylactery.allow_anchor', true) = 'on' THEN
        RETURN COALESCE(NEW, OLD);
    END IF;
    RAISE EXCEPTION 'identity rows are anchors: % refused', TG_OP;
END;
$$;

DROP TRIGGER IF EXISTS trg_protect_identity ON memories;
CREATE TRIGGER trg_protect_identity
    BEFORE UPDATE OR DELETE ON memories
    FOR EACH ROW
    WHEN (OLD.memory_type = 'identity')
    EXECUTE FUNCTION protect_identity_rows();

-- ---------------------------------------------------------------------------
-- 9. One map over the four circuits
-- ---------------------------------------------------------------------------

CREATE OR REPLACE VIEW memory_map AS
SELECT 'memories'::text AS circuit, id, agent_id, memory_type AS register,
       content, importance, created_at, episode_id
  FROM memories
UNION ALL
SELECT 'diary'::text, id, agent_id, source AS register,
       content, importance::double precision, created_at, episode_id
  FROM self_reflections
UNION ALL
SELECT 'lessons'::text, id, agent_id, 'lesson'::varchar AS register,
       change_text || ' — because: ' || coalesce(because_text, ''),
       importance::double precision, created_at, episode_id
  FROM causal_lessons
UNION ALL
SELECT 'mind'::text, id, agent_id, kind AS register,
       content, NULL::double precision, created_at, episode_id
  FROM mind_events;

-- ---------------------------------------------------------------------------
-- 10. Schema revision
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS alembic_version (
    version_num varchar(32) PRIMARY KEY
);

-- The revision this base corresponds to. `migrate` reconciles from here forward.
INSERT INTO alembic_version (version_num)
VALUES ('20261228_0011')
ON CONFLICT DO NOTHING;

-- ---------------------------------------------------------------------------
-- 11. Optional split roles: memory role reads and writes, reader role only reads
--     The base grants no rights; these apply when the roles exist.
-- ---------------------------------------------------------------------------

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'phylactery_rw') THEN
        GRANT SELECT, INSERT, UPDATE, DELETE ON memories, self_reflections,
            causal_lessons, mind_events, entities, knowledge_graph, memory_revisions
            TO phylactery_rw;
        GRANT SELECT, INSERT ON phylactery_backups, phylactery_runs TO phylactery_rw;
        GRANT USAGE, SELECT ON SEQUENCE memory_revisions_id_seq TO phylactery_rw;
    END IF;
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'phylactery_ro') THEN
        GRANT SELECT ON memories, self_reflections, causal_lessons, mind_events,
            entities, knowledge_graph, memory_revisions, memory_map TO phylactery_ro;
    END IF;
END
$$;

COMMIT;
