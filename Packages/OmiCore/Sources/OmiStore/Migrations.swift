import Foundation
import GRDB

/// Append-only schema migrations (Step 3.9, Appendix B). Never edit a shipped migration; add a new one.
///
/// Conventions:
/// - Every `*_at` column is Unix epoch **milliseconds**.
/// - External-content FTS5 tables (`fact_fts`, `activity_fts`, `clipboard_fts`, `meeting_fts`) are kept in sync
///   by triggers. Standalone FTS tables (`episode_fts`, `digest_fts`) are written by their owners. `turn_fts` is
///   kept in sync by triggers since v9; `turn_fts.rowid` must equal the `turn` row's rowid (retention relies on it).
public enum OmiMigrations {
    public static let identifiers = [
        "v1_core", "v2_memory", "v3_resolve", "v4_privacy", "v5_timeline", "v6_meetings", "v7_skills", "v8_proactive",
        "v9_memory_reliability", "v10_learning",
    ]

    public static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1_core") { db in try db.execute(sql: v1Core) }
        migrator.registerMigration("v2_memory") { db in try db.execute(sql: v2Memory) }
        migrator.registerMigration("v3_resolve") { db in try db.execute(sql: v3Resolve) }
        migrator.registerMigration("v4_privacy") { db in try db.execute(sql: v4Privacy) }
        migrator.registerMigration("v5_timeline") { db in try db.execute(sql: v5Timeline) }
        migrator.registerMigration("v6_meetings") { db in try db.execute(sql: v6Meetings) }
        migrator.registerMigration("v7_skills") { db in try db.execute(sql: v7Skills) }
        migrator.registerMigration("v8_proactive") { db in try db.execute(sql: v8Proactive) }
        migrator.registerMigration("v9_memory_reliability") { db in try db.execute(sql: v9MemoryReliability) }
        migrator.registerMigration("v10_learning") { db in try db.execute(sql: v10Learning) }
        return migrator
    }

    static let v1Core = """
        CREATE TABLE session (
          id TEXT PRIMARY KEY, started_at INTEGER NOT NULL, ended_at INTEGER,
          trigger TEXT NOT NULL CHECK (trigger IN ('wake_hey','wake_plain','tap','typed','dictation','follow_up')),
          voice_id TEXT CHECK (voice_id IN ('owner','uncertain','not_owner','keyboard')),
          language TEXT, episode_extracted INTEGER NOT NULL DEFAULT 0, do_not_remember INTEGER NOT NULL DEFAULT 0
        );
        CREATE TABLE turn (
          id TEXT PRIMARY KEY, session_id TEXT NOT NULL REFERENCES session(id) ON DELETE CASCADE,
          role TEXT NOT NULL CHECK (role IN ('user','assistant','tool_summary')),
          text TEXT,
          language TEXT, interrupted_at_word INTEGER, asr_engine TEXT, audio_ms INTEGER,
          created_at INTEGER NOT NULL
        );
        CREATE INDEX turn_session ON turn(session_id, created_at);
        CREATE TABLE task (
          id TEXT PRIMARY KEY, session_id TEXT REFERENCES session(id), title TEXT NOT NULL,
          status TEXT NOT NULL CHECK (status IN ('running','done','failed','cancelled','needs_input','interrupted')),
          started_at INTEGER NOT NULL, finished_at INTEGER, total_ms INTEGER,
          cost_inr REAL NOT NULL DEFAULT 0, models TEXT, error_code TEXT, background INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX task_started ON task(started_at DESC);
        CREATE TABLE step (
          id TEXT PRIMARY KEY, task_id TEXT NOT NULL REFERENCES task(id) ON DELETE CASCADE, idx INTEGER NOT NULL,
          tool TEXT NOT NULL, args_json TEXT NOT NULL, result_json TEXT, risk TEXT NOT NULL,
          confirmed_by TEXT CHECK (confirmed_by IN ('voice','key','touch_id','not_needed')),
          status TEXT NOT NULL, verification TEXT, started_at INTEGER NOT NULL, duration_ms INTEGER
        );
        CREATE INDEX step_task ON step(task_id, idx);
        CREATE TABLE llm_call (
          id TEXT PRIMARY KEY, task_id TEXT REFERENCES task(id) ON DELETE SET NULL, provider TEXT NOT NULL,
          model TEXT NOT NULL, job TEXT NOT NULL, input_tokens INTEGER, cached_tokens INTEGER, output_tokens INTEGER,
          ttft_ms INTEGER, total_ms INTEGER, cost_inr REAL, status TEXT NOT NULL, masked_excerpt TEXT, created_at INTEGER NOT NULL
        );
        CREATE INDEX llm_call_created ON llm_call(created_at DESC);
        CREATE TABLE undo_entry (
          id TEXT PRIMARY KEY, step_id TEXT NOT NULL REFERENCES step(id) ON DELETE CASCADE,
          kind TEXT NOT NULL, payload_json TEXT NOT NULL, expires_at INTEGER NOT NULL, undone_at INTEGER
        );
        CREATE TABLE metric_daily (
          day TEXT NOT NULL, stage TEXT NOT NULL, count INTEGER NOT NULL, p50_ms INTEGER, p95_ms INTEGER, max_ms INTEGER,
          PRIMARY KEY (day, stage)
        );
        CREATE TABLE feature_request (id TEXT PRIMARY KEY, utterance TEXT NOT NULL, feature TEXT, created_at INTEGER NOT NULL);
        """

    static let v2Memory = """
        CREATE TABLE entity (
          id TEXT PRIMARY KEY, kind TEXT NOT NULL CHECK (kind IN ('person','project','place','org','app','other')),
          display_name TEXT NOT NULL, canonical_name TEXT NOT NULL, contact_id TEXT, aliases_json TEXT NOT NULL DEFAULT '[]',
          notes TEXT, importance REAL NOT NULL DEFAULT 0.3, created_at INTEGER NOT NULL, last_mentioned_at INTEGER
        );
        CREATE TABLE episode (
          id TEXT PRIMARY KEY, session_id TEXT REFERENCES session(id), started_at INTEGER NOT NULL, ended_at INTEGER NOT NULL,
          summary TEXT NOT NULL, topics_json TEXT, people_json TEXT, decisions_json TEXT, outcome TEXT,
          language TEXT, importance REAL NOT NULL DEFAULT 0.3
        );
        CREATE TABLE fact (
          id INTEGER PRIMARY KEY, subject_entity_id TEXT REFERENCES entity(id), predicate TEXT NOT NULL, object_text TEXT,
          text TEXT NOT NULL, type TEXT NOT NULL, sensitivity TEXT NOT NULL CHECK (sensitivity IN ('normal','personal','sensitive')),
          confidence REAL NOT NULL, importance REAL NOT NULL, tentative INTEGER NOT NULL DEFAULT 0,
          source_episode_id TEXT REFERENCES episode(id), created_at INTEGER NOT NULL, last_confirmed_at INTEGER,
          last_used_at INTEGER, use_count INTEGER NOT NULL DEFAULT 0, pinned INTEGER NOT NULL DEFAULT 0,
          superseded_by INTEGER REFERENCES fact(id), deleted_at INTEGER
        );
        CREATE INDEX fact_subject ON fact(subject_entity_id, predicate) WHERE deleted_at IS NULL AND superseded_by IS NULL;
        CREATE TABLE fact_history (fact_id INTEGER NOT NULL REFERENCES fact(id), old_text TEXT, new_text TEXT, changed_at INTEGER NOT NULL, reason TEXT);
        CREATE TABLE entity_link (entity_id TEXT NOT NULL REFERENCES entity(id), target_kind TEXT NOT NULL, target_id TEXT NOT NULL,
          PRIMARY KEY (entity_id, target_kind, target_id));
        CREATE TABLE open_loop (
          id INTEGER PRIMARY KEY, text TEXT NOT NULL, owner_side TEXT NOT NULL CHECK (owner_side IN ('me','them')),
          counterpart_entity_id TEXT REFERENCES entity(id), due_at INTEGER,
          status TEXT NOT NULL CHECK (status IN ('open','done','dropped','expired')),
          source_episode_id TEXT REFERENCES episode(id), created_at INTEGER NOT NULL, closed_at INTEGER, nudged_at INTEGER
        );
        CREATE TABLE digest (id TEXT PRIMARY KEY, period TEXT NOT NULL CHECK (period IN ('day','week','month')),
          period_start TEXT NOT NULL, summary TEXT NOT NULL, highlights_json TEXT, UNIQUE (period, period_start));
        CREATE TABLE memory_vector (id INTEGER PRIMARY KEY, owner_kind TEXT NOT NULL, owner_id TEXT NOT NULL,
          model TEXT NOT NULL, dim INTEGER NOT NULL, vector BLOB NOT NULL, created_at INTEGER NOT NULL, UNIQUE (owner_kind, owner_id, model));
        CREATE VIRTUAL TABLE fact_fts USING fts5(text, content='fact', content_rowid='id', tokenize='unicode61 remove_diacritics 2');
        CREATE VIRTUAL TABLE episode_fts USING fts5(summary, topics, tokenize='unicode61 remove_diacritics 2');
        CREATE VIRTUAL TABLE digest_fts USING fts5(summary, tokenize='unicode61 remove_diacritics 2');
        CREATE VIRTUAL TABLE turn_fts USING fts5(text, tokenize='unicode61 remove_diacritics 2');

        CREATE TRIGGER fact_fts_ai AFTER INSERT ON fact BEGIN
          INSERT INTO fact_fts(rowid, text) VALUES (new.id, new.text);
        END;
        CREATE TRIGGER fact_fts_ad AFTER DELETE ON fact BEGIN
          INSERT INTO fact_fts(fact_fts, rowid, text) VALUES ('delete', old.id, old.text);
        END;
        CREATE TRIGGER fact_fts_au AFTER UPDATE OF text ON fact BEGIN
          INSERT INTO fact_fts(fact_fts, rowid, text) VALUES ('delete', old.id, old.text);
          INSERT INTO fact_fts(rowid, text) VALUES (new.id, new.text);
        END;
        """

    static let v3Resolve = """
        CREATE TABLE contact (
          id TEXT PRIMARY KEY, entity_id TEXT REFERENCES entity(id), source TEXT NOT NULL CHECK (source IN ('whatsapp','google','macos','gmail','manual')),
          source_id TEXT, display_name TEXT NOT NULL, display_norm TEXT NOT NULL, squash TEXT NOT NULL,
          phonetic1 TEXT, phonetic2 TEXT, roles_json TEXT, labels_json TEXT, phones_json TEXT, emails_json TEXT,
          has_whatsapp INTEGER NOT NULL DEFAULT 0, interaction_count INTEGER NOT NULL DEFAULT 0, last_interaction_at INTEGER,
          updated_at INTEGER NOT NULL, UNIQUE (source, source_id)
        );
        CREATE INDEX contact_norm ON contact(display_norm);
        CREATE TABLE alias (id INTEGER PRIMARY KEY, entity_kind TEXT NOT NULL, phrase_norm TEXT NOT NULL, target_id TEXT NOT NULL,
          target_display TEXT NOT NULL, source TEXT NOT NULL CHECK (source IN ('learned','manual','builtin')),
          confidence REAL NOT NULL DEFAULT 1, uses INTEGER NOT NULL DEFAULT 0, last_used_at INTEGER, UNIQUE (entity_kind, phrase_norm, target_id));
        CREATE TABLE project (id TEXT PRIMARY KEY, name TEXT NOT NULL, path TEXT NOT NULL UNIQUE, git_remote TEXT,
          subapps_json TEXT, commands_json TEXT, ports_json TEXT, safe_scripts_json TEXT, last_used_at INTEGER);
        CREATE TABLE chrome_profile (directory TEXT PRIMARY KEY, display_name TEXT, email TEXT, aliases_json TEXT,
          extension_connected_at INTEGER, enabled INTEGER NOT NULL DEFAULT 1);
        """

    static let v4Privacy = """
        CREATE TABLE never_send (id INTEGER PRIMARY KEY, kind TEXT NOT NULL, value TEXT NOT NULL, created_at INTEGER NOT NULL, UNIQUE (kind, value));
        CREATE TABLE outbound_audit (llm_call_id TEXT PRIMARY KEY REFERENCES llm_call(id) ON DELETE CASCADE,
          classes_json TEXT NOT NULL, mask_counts_json TEXT NOT NULL, screenshot INTEGER NOT NULL DEFAULT 0);
        """

    static let v5Timeline = """
        CREATE TABLE activity (id INTEGER PRIMARY KEY, kind TEXT NOT NULL CHECK (kind IN ('app','window','page','file')),
          app TEXT, title TEXT, url TEXT, path TEXT, profile TEXT, started_at INTEGER NOT NULL, ended_at INTEGER);
        CREATE INDEX activity_time ON activity(started_at DESC);
        CREATE VIRTUAL TABLE activity_fts USING fts5(title, url, path, content='activity', content_rowid='id');
        CREATE TABLE clipboard_item (id INTEGER PRIMARY KEY, kind TEXT NOT NULL, text TEXT, url TEXT, paths_json TEXT,
          source_app TEXT, copied_at INTEGER NOT NULL);
        CREATE VIRTUAL TABLE clipboard_fts USING fts5(text, url, content='clipboard_item', content_rowid='id');

        CREATE TRIGGER activity_fts_ai AFTER INSERT ON activity BEGIN
          INSERT INTO activity_fts(rowid, title, url, path) VALUES (new.id, new.title, new.url, new.path);
        END;
        CREATE TRIGGER activity_fts_ad AFTER DELETE ON activity BEGIN
          INSERT INTO activity_fts(activity_fts, rowid, title, url, path) VALUES ('delete', old.id, old.title, old.url, old.path);
        END;
        CREATE TRIGGER activity_fts_au AFTER UPDATE OF title, url, path ON activity BEGIN
          INSERT INTO activity_fts(activity_fts, rowid, title, url, path) VALUES ('delete', old.id, old.title, old.url, old.path);
          INSERT INTO activity_fts(rowid, title, url, path) VALUES (new.id, new.title, new.url, new.path);
        END;
        CREATE TRIGGER clipboard_fts_ai AFTER INSERT ON clipboard_item BEGIN
          INSERT INTO clipboard_fts(rowid, text, url) VALUES (new.id, new.text, new.url);
        END;
        CREATE TRIGGER clipboard_fts_ad AFTER DELETE ON clipboard_item BEGIN
          INSERT INTO clipboard_fts(clipboard_fts, rowid, text, url) VALUES ('delete', old.id, old.text, old.url);
        END;
        CREATE TRIGGER clipboard_fts_au AFTER UPDATE OF text, url ON clipboard_item BEGIN
          INSERT INTO clipboard_fts(clipboard_fts, rowid, text, url) VALUES ('delete', old.id, old.text, old.url);
          INSERT INTO clipboard_fts(rowid, text, url) VALUES (new.id, new.text, new.url);
        END;
        """

    static let v6Meetings = """
        CREATE TABLE meeting (id TEXT PRIMARY KEY, title TEXT, calendar_event_id TEXT, platform TEXT NOT NULL DEFAULT 'meet',
          started_at INTEGER NOT NULL, ended_at INTEGER, participants_json TEXT, summary_json TEXT, episode_id TEXT REFERENCES episode(id));
        CREATE TABLE meeting_segment (id INTEGER PRIMARY KEY, meeting_id TEXT NOT NULL REFERENCES meeting(id) ON DELETE CASCADE,
          start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL, speaker TEXT NOT NULL, text TEXT);
        CREATE VIRTUAL TABLE meeting_fts USING fts5(text, speaker, content='meeting_segment', content_rowid='id');

        CREATE TRIGGER meeting_fts_ai AFTER INSERT ON meeting_segment BEGIN
          INSERT INTO meeting_fts(rowid, text, speaker) VALUES (new.id, new.text, new.speaker);
        END;
        CREATE TRIGGER meeting_fts_ad AFTER DELETE ON meeting_segment BEGIN
          INSERT INTO meeting_fts(meeting_fts, rowid, text, speaker) VALUES ('delete', old.id, old.text, old.speaker);
        END;
        CREATE TRIGGER meeting_fts_au AFTER UPDATE OF text, speaker ON meeting_segment BEGIN
          INSERT INTO meeting_fts(meeting_fts, rowid, text, speaker) VALUES ('delete', old.id, old.text, old.speaker);
          INSERT INTO meeting_fts(rowid, text, speaker) VALUES (new.id, new.text, new.speaker);
        END;
        """

    static let v7Skills = """
        CREATE TABLE skill (id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE, source TEXT NOT NULL CHECK (source IN ('builtin','learned','user','mcp')),
          yaml TEXT NOT NULL, enabled INTEGER NOT NULL DEFAULT 1, runs INTEGER NOT NULL DEFAULT 0, avg_ms INTEGER, last_run_at INTEGER);
        CREATE TABLE skill_run (id TEXT PRIMARY KEY, skill_id TEXT NOT NULL REFERENCES skill(id) ON DELETE CASCADE,
          task_id TEXT REFERENCES task(id), status TEXT NOT NULL, duration_ms INTEGER, created_at INTEGER NOT NULL);
        """

    /// Proactive assistant (D1–D3): watchers and reminders, what was shown when (rate limits), small key/value state.
    static let v8Proactive = """
        CREATE TABLE watcher (
          id TEXT PRIMARY KEY, kind TEXT NOT NULL CHECK (kind IN ('time','whatsapp_reply','email_from','build_done')),
          condition TEXT NOT NULL, target TEXT, note TEXT, fire_at INTEGER, baseline TEXT,
          status TEXT NOT NULL CHECK (status IN ('active','fired','cancelled','expired')),
          created_at INTEGER NOT NULL, last_checked_at INTEGER, fired_at INTEGER, expires_at INTEGER
        );
        CREATE INDEX watcher_active ON watcher(status, fire_at);
        CREATE TABLE proactive_log (key TEXT NOT NULL, kind TEXT NOT NULL, shown_at INTEGER NOT NULL);
        CREATE INDEX proactive_log_key ON proactive_log(key, shown_at);
        CREATE INDEX proactive_log_time ON proactive_log(shown_at);
        CREATE TABLE proactive_state (key TEXT PRIMARY KEY, value TEXT NOT NULL);
        """

    /// Memory reliability (Phase 2):
    /// - `turn_fts` is written by triggers (it was never written before) and backfilled from existing turns.
    /// - `episode(started_at)` index for recap and backfill queries.
    /// - Facts written while the owner name was empty started with "there " ("there lives in Pune"): repaired.
    static let v9MemoryReliability = """
        CREATE TRIGGER turn_fts_ai AFTER INSERT ON turn WHEN new.text IS NOT NULL BEGIN
          INSERT INTO turn_fts(rowid, text) VALUES (new.rowid, new.text);
        END;
        CREATE TRIGGER turn_fts_ad AFTER DELETE ON turn BEGIN
          DELETE FROM turn_fts WHERE rowid = old.rowid;
        END;
        CREATE TRIGGER turn_fts_au AFTER UPDATE OF text ON turn BEGIN
          DELETE FROM turn_fts WHERE rowid = old.rowid;
          INSERT INTO turn_fts(rowid, text) SELECT new.rowid, new.text WHERE new.text IS NOT NULL;
        END;
        INSERT INTO turn_fts(rowid, text)
          SELECT rowid, text FROM turn WHERE text IS NOT NULL AND rowid NOT IN (SELECT rowid FROM turn_fts);

        CREATE INDEX IF NOT EXISTS episode_started ON episode(started_at);
        CREATE INDEX IF NOT EXISTS episode_session ON episode(session_id);
        CREATE INDEX IF NOT EXISTS turn_session_role ON turn(session_id, role);
        CREATE INDEX IF NOT EXISTS step_status ON step(status) WHERE status = 'running';

        UPDATE fact SET text = 'The owner''s ' || substr(text, 9) WHERE substr(text, 1, 8) = 'there''s ';
        UPDATE fact SET text = 'The owner ' || substr(text, 7) WHERE substr(text, 1, 6) = 'there ';
        UPDATE episode SET summary = 'The owner''s ' || substr(summary, 9) WHERE substr(summary, 1, 8) = 'there''s ';
        UPDATE episode SET summary = 'The owner ' || substr(summary, 7) WHERE substr(summary, 1, 6) = 'there ';
        """

    /// Learning foundation (I1/I2/I4). `task` + `step` already hold each turn's trace; this adds:
    /// - `task_feedback`: what the owner said next ("no, the other one" -1, "thanks" +1, undo -1), as rewards.
    /// - `workflow`: multi-step runs that worked, as tool chains (tool names + argument names only, no values),
    ///   found again by keywords and shown to the planner as "what worked before".
    static let v10Learning = """
        CREATE TABLE task_feedback (
          id TEXT PRIMARY KEY, task_id TEXT NOT NULL REFERENCES task(id) ON DELETE CASCADE,
          signal TEXT NOT NULL CHECK (signal IN ('correction','retry','undo','thanks','declined')),
          reward REAL NOT NULL, created_at INTEGER NOT NULL
        );
        CREATE INDEX task_feedback_task ON task_feedback(task_id);
        CREATE TABLE workflow (
          id TEXT PRIMARY KEY, signature TEXT NOT NULL UNIQUE, intent TEXT NOT NULL, keywords TEXT NOT NULL,
          steps_json TEXT NOT NULL, successes INTEGER NOT NULL DEFAULT 0, failures INTEGER NOT NULL DEFAULT 0,
          created_at INTEGER NOT NULL, last_used_at INTEGER NOT NULL
        );
        CREATE INDEX workflow_used ON workflow(last_used_at);
        """
}
