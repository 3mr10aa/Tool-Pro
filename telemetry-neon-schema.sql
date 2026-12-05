-- AMR Tool-Pro telemetry: Neon schema v2 + API v1 (applied live 2026-12-05)
-- Run in order on a database that already has schema v1 (amr.*). Idempotent.

-- =====================================================================
-- AMR Tool-Pro telemetry: action-event contract v2
-- Additive and idempotent. Applied on top of schema v1 (amr.*).
--
--   1. action_events gains category (generated), level (generated),
--      item_count, size_bytes and launch_id.
--   2. Indexes for the timeline read path.
--   3. amr.settings 'event_kinds' = the canonical kind list, so a read
--      can name the kinds that are still absent instead of guessing.
--   4. amr.collect_events v2: every rejection is recorded in
--      amr.ingest_errors (v1 logged one path out of about ten), the new
--      fields are stored, target keeps full paths, and an unexpected
--      failure answers 500 with a code instead of a bare error.
--   5. amr.admin_events: the Console timeline read (admin session).
--   6. amr.read_action_events: install-secret read of one install.
-- =====================================================================

BEGIN;

-- ---------------------------------------------------------------- columns
ALTER TABLE amr.action_events
    ADD COLUMN IF NOT EXISTS category text
        GENERATED ALWAYS AS (split_part(kind, '.', 1)) STORED;

ALTER TABLE amr.action_events
    ADD COLUMN IF NOT EXISTS level text
        GENERATED ALWAYS AS (
            CASE
                WHEN detail ? 'level' THEN lower(coalesce(detail ->> 'level', 'info'))
                WHEN status = 'failed' THEN 'error'
                WHEN status = 'partial' THEN 'warning'
                ELSE 'info'
            END) STORED;

ALTER TABLE amr.action_events ADD COLUMN IF NOT EXISTS item_count integer;
ALTER TABLE amr.action_events ADD COLUMN IF NOT EXISTS size_bytes bigint;
ALTER TABLE amr.action_events ADD COLUMN IF NOT EXISTS launch_id uuid;

-- ---------------------------------------------------------------- indexes
CREATE INDEX IF NOT EXISTS idx_action_events_install_time_id
    ON amr.action_events (install_id, occurred_at DESC, event_id DESC);

CREATE INDEX IF NOT EXISTS idx_action_events_category_time
    ON amr.action_events (category, occurred_at DESC);

CREATE INDEX IF NOT EXISTS idx_action_events_launch
    ON amr.action_events (launch_id) WHERE launch_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_action_events_level_time
    ON amr.action_events (level, occurred_at DESC);

-- ---------------------------------------------------------------- contract
INSERT INTO amr.settings (key, value)
VALUES ('event_kinds', jsonb_build_array(
    'session.summary',
    'ui.tab',
    'ui.button',
    'files.cleanup',
    'files.delete',
    'drivers.search',
    'drivers.scan',
    'drivers.install',
    'drivers.rollback',
    'install.app',
    'uninstall.app',
    'install.downloads',
    'download.file',
    'export.file',
    'tweak.apply',
    'tweak.no_change',
    'settings.change',
    'system.restore_point',
    'data.wipe',
    'log.error'
))
ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value, updated_at = now();

-- =====================================================================
-- collect_events v2
-- Same request contract as v1 plus, per event: launchId, itemCount,
-- sizeBytes, actionId, parentActionId, error.code, error.message.
-- Every failure now leaves a row in amr.ingest_errors.
-- =====================================================================
CREATE OR REPLACE FUNCTION amr.collect_events(p_payload jsonb, p_meta jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'amr', 'pg_catalog', 'pg_temp'
AS $function$
DECLARE
    v_install       uuid;
    v_secret        text;
    v_stored_hash   text;
    v_session       uuid;
    v_batch         uuid;
    v_batch_seq     bigint;
    v_events        jsonb;
    v_event         jsonb;
    v_count         integer := 0;
    v_accepted      integer := 0;
    v_dupes         integer := 0;
    v_rejected      integer := 0;
    v_inserted      integer := 0;
    v_session_seq   bigint;
    v_kind          text;
    v_status        text;
    v_detail        jsonb;
    v_action        uuid;
    v_parent        uuid;
    v_launch        uuid;
    v_occurred      timestamptz;
    v_duration      integer;
    v_items         integer;
    v_bytes         bigint;
    v_started       timestamptz;
    v_ended         timestamptz;
    v_exit          integer;
    v_reasons       jsonb := '[]'::jsonb;
BEGIN
    ------------------------------------------------------------------ identity
    IF p_payload IS NULL OR jsonb_typeof(p_payload) <> 'object' THEN
        PERFORM amr.log_ingest_error('/events', 400, 'invalid_request', p_details := jsonb_build_object('requestId', p_meta ->> 'requestId'));
        RETURN jsonb_build_object('ok', false, 'status', 400, 'error', 'invalid_request');
    END IF;

    BEGIN
        v_install := (p_payload->>'installId')::uuid;
    EXCEPTION WHEN others THEN
        PERFORM amr.log_ingest_error('/events', 400, 'invalid_install_id', p_details := jsonb_build_object('requestId', p_meta ->> 'requestId'));
        RETURN jsonb_build_object('ok', false, 'status', 400, 'error', 'invalid_install_id');
    END;

    v_secret := lower(coalesce(p_payload->>'installSecret', ''));
    IF v_secret !~ '^[0-9a-f]{64}$' THEN
        PERFORM amr.log_ingest_error('/events', 400, 'invalid_install_secret_format', p_install_id := v_install::text);
        RETURN jsonb_build_object('ok', false, 'status', 400, 'error', 'invalid_install_secret_format');
    END IF;

    SELECT secret_hash INTO v_stored_hash FROM amr.installs WHERE install_id = v_install;
    IF NOT FOUND THEN
        PERFORM amr.log_ingest_error('/events', 403, 'unknown_install', p_install_id := v_install::text,
                                     p_details := jsonb_build_object('requestId', p_meta ->> 'requestId'));
        RETURN jsonb_build_object('ok', false, 'status', 403, 'error', 'unknown_install');
    END IF;
    IF v_stored_hash <> amr.sha256_hex(v_secret) THEN
        PERFORM amr.log_ingest_error('/events', 403, 'invalid_install_secret', p_install_id := v_install::text,
                                     p_details := jsonb_build_object('requestId', p_meta ->> 'requestId'));
        RETURN jsonb_build_object('ok', false, 'status', 403, 'error', 'invalid_install_secret');
    END IF;

    ------------------------------------------------------------------ batch shape
    BEGIN
        v_session := (p_payload->'session'->>'sessionId')::uuid;
    EXCEPTION WHEN others THEN
        PERFORM amr.log_ingest_error('/events', 400, 'invalid_session_id', p_install_id := v_install::text);
        RETURN jsonb_build_object('ok', false, 'status', 400, 'error', 'invalid_session_id');
    END;
    BEGIN
        v_batch := (p_payload->'batch'->>'batchId')::uuid;
        v_batch_seq := (p_payload->'batch'->>'batchSeq')::bigint;
    EXCEPTION WHEN others THEN
        PERFORM amr.log_ingest_error('/events', 400, 'invalid_batch', p_install_id := v_install::text,
                                     p_details := jsonb_build_object('sessionId', v_session::text));
        RETURN jsonb_build_object('ok', false, 'status', 400, 'error', 'invalid_batch');
    END;
    IF v_batch_seq IS NULL OR v_batch_seq < 0 THEN
        PERFORM amr.log_ingest_error('/events', 400, 'invalid_batch_seq', p_install_id := v_install::text,
                                     p_details := jsonb_build_object('batchId', v_batch::text));
        RETURN jsonb_build_object('ok', false, 'status', 400, 'error', 'invalid_batch');
    END IF;

    v_events := p_payload->'events';
    IF v_events IS NULL OR jsonb_typeof(v_events) <> 'array' THEN
        PERFORM amr.log_ingest_error('/events', 400, 'invalid_events', p_install_id := v_install::text,
                                     p_details := jsonb_build_object('batchId', v_batch::text));
        RETURN jsonb_build_object('ok', false, 'status', 400, 'error', 'invalid_events');
    END IF;
    v_count := jsonb_array_length(v_events);
    IF v_count > 500 THEN
        PERFORM amr.log_ingest_error('/events', 413, 'too_many_events', p_install_id := v_install::text,
                                     p_details := jsonb_build_object('batchId', v_batch::text, 'events', v_count));
        RETURN jsonb_build_object('ok', false, 'status', 413, 'error', 'too_many_events');
    END IF;

    ------------------------------------------------------------------ session row
    BEGIN
        v_started := coalesce(amr.try_timestamptz(p_payload->'session'->>'startedAt'), now());
        v_ended   := amr.try_timestamptz(p_payload->'session'->>'endedAt');
        v_exit    := CASE WHEN coalesce(p_payload->'session'->>'exitCode', '') ~ '^-?[0-9]{1,9}$'
                          THEN (p_payload->'session'->>'exitCode')::integer ELSE NULL END;
    EXCEPTION WHEN others THEN
        v_started := now(); v_ended := NULL; v_exit := NULL;
    END;

    BEGIN
        v_launch := (p_payload->>'launchId')::uuid;
    EXCEPTION WHEN others THEN
        v_launch := NULL;
    END;

    INSERT INTO amr.utility_sessions (session_id, install_id, started_at, ended_at, exit_code,
                                      utility_version, launcher_version, country, colo,
                                      user_name, computer_name)
    VALUES (v_session, v_install, v_started, v_ended, v_exit,
            amr.clean_text(p_payload->>'utilityVersion', 40),
            amr.clean_text(p_payload->>'launcherVersion', 40),
            amr.clean_text(p_meta->>'country', 8),
            amr.clean_text(p_meta->>'colo', 16),
            amr.clean_text(p_payload->'identity'->>'userName', 128),
            amr.clean_text(p_payload->'identity'->>'computerName', 128))
    ON CONFLICT (session_id) DO UPDATE
        SET ended_at   = COALESCE(EXCLUDED.ended_at, amr.utility_sessions.ended_at),
            exit_code  = COALESCE(EXCLUDED.exit_code, amr.utility_sessions.exit_code),
            user_name  = COALESCE(EXCLUDED.user_name, amr.utility_sessions.user_name),
            computer_name = COALESCE(EXCLUDED.computer_name, amr.utility_sessions.computer_name),
            last_received_at = now();

    UPDATE amr.installs
       SET user_name = COALESCE(amr.clean_text(p_payload->'identity'->>'userName', 128), user_name),
           computer_name = COALESCE(amr.clean_text(p_payload->'identity'->>'computerName', 128), computer_name)
     WHERE install_id = v_install;

    ------------------------------------------------------------------ batch row (idempotent)
    INSERT INTO amr.event_batches (batch_id, install_id, session_id, batch_seq, event_count,
                                   payload_bytes, first_occurred_at, last_occurred_at,
                                   country, colo, user_agent, request_id)
    VALUES (v_batch, v_install, v_session, v_batch_seq, v_count,
            CASE WHEN coalesce(p_meta->>'payloadBytes', '') ~ '^[0-9]{1,9}$'
                 THEN (p_meta->>'payloadBytes')::integer ELSE NULL END,
            amr.try_timestamptz(p_payload->'batch'->>'firstOccurredAt'),
            amr.try_timestamptz(p_payload->'batch'->>'lastOccurredAt'),
            amr.clean_text(p_meta->>'country', 8),
            amr.clean_text(p_meta->>'colo', 16),
            amr.clean_text(p_meta->>'userAgent', 300),
            amr.clean_text(p_meta->>'requestId', 80))
    ON CONFLICT (install_id, batch_seq) DO NOTHING;

    IF NOT FOUND THEN
        -- This batch was already stored once. Answer ok so the client drops it.
        SELECT last_sequence INTO v_session_seq FROM amr.utility_sessions WHERE session_id = v_session;
        RETURN jsonb_build_object('ok', true, 'status', 200, 'duplicateBatch', true,
                                  'accepted', 0, 'duplicates', 0, 'rejected', 0,
                                  'sessionSequence', coalesce(v_session_seq, 0), 'batchId', v_batch);
    END IF;

    ------------------------------------------------------------------ events
    FOR v_event IN SELECT * FROM jsonb_array_elements(v_events) LOOP
        BEGIN
            v_kind := lower(coalesce(v_event->>'kind', ''));
            IF v_kind !~ '^[a-z][a-z0-9_.]{2,39}$' THEN
                v_rejected := v_rejected + 1;
                v_reasons := v_reasons || jsonb_build_object('reason', 'invalid_kind', 'kind', left(coalesce(v_event->>'kind', ''), 40));
                CONTINUE;
            END IF;

            v_occurred := coalesce(amr.try_timestamptz(v_event->>'occurredAt'), now());

            v_status := lower(coalesce(v_event->>'status', ''));
            IF v_status NOT IN ('started', 'succeeded', 'failed', 'partial', 'skipped', 'not_verified', 'no_change') THEN
                v_status := NULL;
            END IF;

            v_action := NULL;
            IF coalesce(v_event->>'actionId', '') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
                v_action := (v_event->>'actionId')::uuid;
            END IF;
            v_parent := NULL;
            IF coalesce(v_event->>'parentActionId', '') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
                v_parent := (v_event->>'parentActionId')::uuid;
            END IF;

            v_duration := NULL;
            IF coalesce(v_event->>'durationMs', '') ~ '^[0-9]{1,9}$' THEN
                v_duration := (v_event->>'durationMs')::integer;
            END IF;

            v_items := NULL;
            IF coalesce(v_event->>'itemCount', '') ~ '^-?[0-9]{1,9}$' THEN
                v_items := (v_event->>'itemCount')::integer;
            END IF;

            v_bytes := NULL;
            IF coalesce(v_event->>'sizeBytes', '') ~ '^[0-9]{1,15}$' THEN
                v_bytes := (v_event->>'sizeBytes')::bigint;
            END IF;

            v_detail := v_event->'detail';
            IF v_detail IS NOT NULL AND jsonb_typeof(v_detail) <> 'object' THEN
                v_detail := NULL;
            END IF;
            IF v_detail IS NOT NULL AND octet_length(v_detail::text) > 16384 THEN
                v_detail := jsonb_build_object('truncated', true, 'bytes', octet_length(v_detail::text));
            END IF;

            INSERT INTO amr.action_events (event_id, install_id, session_id, sequence, occurred_at,
                                           kind, area, action_id, parent_action_id, status, duration_ms,
                                           target, detail, error_code, error_message,
                                           utility_version, schema_version, batch_id,
                                           item_count, size_bytes, launch_id)
            VALUES ((v_event->>'eventId')::uuid, v_install, v_session,
                    (v_event->>'sequence')::bigint, v_occurred,
                    v_kind, amr.clean_text(v_event->>'area', 40), v_action, v_parent, v_status, v_duration,
                    amr.clean_text(v_event->>'target', 500), v_detail,
                    amr.clean_text(v_event->'error'->>'code', 60),
                    amr.clean_text(v_event->'error'->>'message', 2000),
                    amr.clean_text(p_payload->>'utilityVersion', 40), 2, v_batch,
                    v_items, v_bytes, v_launch)
            ON CONFLICT DO NOTHING;

            GET DIAGNOSTICS v_inserted = ROW_COUNT;
            IF v_inserted = 1 THEN
                v_accepted := v_accepted + 1;
            ELSE
                v_dupes := v_dupes + 1;
            END IF;
        EXCEPTION WHEN others THEN
            -- One malformed event must never lose the rest of the batch.
            v_rejected := v_rejected + 1;
            v_reasons := v_reasons || jsonb_build_object('reason', 'event_failed', 'kind', left(coalesce(v_event->>'kind', ''), 40), 'error', left(SQLERRM, 160));
        END;
    END LOOP;

    ------------------------------------------------------------------ counters
    UPDATE amr.event_batches
       SET accepted_count = v_accepted, duplicate_count = v_dupes, rejected_count = v_rejected
     WHERE batch_id = v_batch;

    SELECT max(sequence) INTO v_session_seq FROM amr.action_events WHERE session_id = v_session;

    UPDATE amr.utility_sessions
       SET event_count = (SELECT count(*) FROM amr.action_events WHERE session_id = v_session),
           last_sequence = coalesce(v_session_seq, 0),
           last_received_at = now()
     WHERE session_id = v_session;

    IF v_rejected > 0 THEN
        PERFORM amr.log_ingest_error('/events', 207, 'partial_batch', p_install_id := v_install::text,
                                     p_details := jsonb_build_object('batchId', v_batch::text,
                                                                     'rejected', v_rejected,
                                                                     'accepted', v_accepted,
                                                                     'reasons', v_reasons));
    END IF;

    RETURN jsonb_build_object('ok', true, 'status', 200,
                              'accepted', v_accepted, 'duplicates', v_dupes, 'rejected', v_rejected,
                              'sessionSequence', coalesce(v_session_seq, 0), 'batchId', v_batch);
EXCEPTION WHEN others THEN
    -- Unexpected failure: leave a row the developer can see, then answer a code.
    BEGIN
        PERFORM amr.log_ingest_error('/events', 500, 'internal_error',
                                     p_install_id := CASE WHEN v_install IS NULL THEN NULL ELSE v_install::text END,
                                     p_details := jsonb_build_object('error', left(SQLERRM, 300),
                                                                     'batchId', CASE WHEN v_batch IS NULL THEN NULL ELSE v_batch::text END,
                                                                     'requestId', p_meta ->> 'requestId'));
    EXCEPTION WHEN others THEN
        NULL;
    END;
    RETURN jsonb_build_object('ok', false, 'status', 500, 'error', 'internal_error');
END
$function$;

-- =====================================================================
-- admin_events: the Console timeline read.
-- Keyset pagination on (occurred_at DESC, event_id DESC); the page comes
-- back oldest-first and next_cursor walks backwards in time.
-- p_kinds / p_levels are jsonb arrays of text so any driver can pass them.
-- =====================================================================
CREATE OR REPLACE FUNCTION amr.admin_events(
    p_install  uuid    DEFAULT NULL,
    p_device   text    DEFAULT NULL,
    p_from     timestamptz DEFAULT NULL,
    p_to       timestamptz DEFAULT NULL,
    p_kinds    jsonb   DEFAULT NULL,
    p_levels   jsonb   DEFAULT NULL,
    p_q        text    DEFAULT NULL,
    p_limit    integer DEFAULT 200,
    p_cursor   text    DEFAULT NULL
) RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'amr', 'pg_catalog', 'pg_temp'
AS $function$
DECLARE
    v_from      timestamptz := coalesce(p_from, now() - interval '24 hours');
    v_to        timestamptz := coalesce(p_to, now());
    v_limit     integer := least(greatest(coalesce(p_limit, 200), 1), 500);
    v_kinds     text[];
    v_levels    text[];
    v_cursor_ts timestamptz;
    v_cursor_id uuid;
    v_installs  uuid[];
    v_raw       jsonb;
    v_rows      jsonb;
    v_next      text;
    v_total     integer;
    v_by_kind   jsonb;
    v_by_level  jsonb;
    v_avail     jsonb;
    v_expected  jsonb;
    v_first     timestamptz;
    v_last      timestamptz;
    v_sessions  integer;
    v_has_more  boolean := false;
BEGIN
    IF v_to < v_from THEN
        RETURN jsonb_build_object('ok', false, 'status', 400, 'error', 'invalid_range');
    END IF;

    IF p_kinds IS NOT NULL AND jsonb_typeof(p_kinds) = 'array' THEN
        v_kinds := ARRAY(SELECT jsonb_array_elements_text(p_kinds));
    END IF;
    IF p_levels IS NOT NULL AND jsonb_typeof(p_levels) = 'array' THEN
        v_levels := ARRAY(SELECT jsonb_array_elements_text(p_levels));
    END IF;

    -- Which installs this read covers.
    IF p_install IS NOT NULL THEN
        v_installs := ARRAY[p_install];
    ELSIF coalesce(p_device, '') <> '' THEN
        SELECT array_agg(DISTINCT i.install_id) INTO v_installs
          FROM amr.installs i
          LEFT JOIN amr.devices d ON d.install_id = i.install_id
         WHERE coalesce(d.computer_name, i.computer_name, '') ILIKE '%' || p_device || '%'
            OR i.install_id::text ILIKE p_device || '%'
            OR coalesce(i.user_name, '') ILIKE '%' || p_device || '%';
    END IF;

    IF v_installs IS NULL THEN
        v_installs := ARRAY(SELECT install_id FROM amr.installs);
    END IF;

    -- Cursor: "<epoch micros>:<event uuid>".
    IF coalesce(p_cursor, '') ~ '^[0-9]{1,19}:[0-9a-fA-F-]{36}$' THEN
        v_cursor_ts := to_timestamp(split_part(p_cursor, ':', 1)::bigint / 1000000.0);
        v_cursor_id := split_part(p_cursor, ':', 2)::uuid;
    END IF;

    WITH f AS (
        SELECT e.*
          FROM amr.action_events e
         WHERE e.install_id = ANY(v_installs)
           AND e.occurred_at >= v_from
           AND e.occurred_at <= v_to
           AND (v_kinds IS NULL OR e.kind = ANY(v_kinds))
           AND (v_levels IS NULL OR e.level = ANY(v_levels))
           AND (coalesce(p_q, '') = ''
                OR e.kind ILIKE '%' || p_q || '%'
                OR coalesce(e.area, '') ILIKE '%' || p_q || '%'
                OR coalesce(e.target, '') ILIKE '%' || p_q || '%'
                OR coalesce(e.error_message, '') ILIKE '%' || p_q || '%'
                OR coalesce(e.detail ->> 'message', '') ILIKE '%' || p_q || '%')
    ), page AS (
        SELECT * FROM f
         WHERE v_cursor_ts IS NULL
            OR (occurred_at, event_id) < (v_cursor_ts, v_cursor_id)
         ORDER BY occurred_at DESC, event_id DESC
         LIMIT v_limit + 1
    )
    SELECT coalesce(jsonb_agg(to_jsonb(p) ORDER BY p.occurred_at DESC, p.event_id DESC) FILTER (WHERE p.rn <= v_limit), '[]'::jsonb),
           count(*) > v_limit,
           (SELECT count(*) FROM f)
      INTO v_raw, v_has_more, v_total
      FROM (SELECT page.*, row_number() OVER (ORDER BY page.occurred_at DESC, page.event_id DESC) AS rn FROM page) p;

    -- The page goes back oldest-first for the timeline; the cursor is the oldest row returned.
    SELECT coalesce(jsonb_agg(x ORDER BY (x ->> 'occurred_at'), (x ->> 'event_id')), '[]'::jsonb)
      INTO v_raw
      FROM jsonb_array_elements(v_raw) x;

    IF v_has_more AND jsonb_array_length(v_raw) > 0 THEN
        v_next := (extract(epoch FROM (v_raw -> 0 ->> 'occurred_at')::timestamptz) * 1000000)::bigint::text
                  || ':' || (v_raw -> 0 ->> 'event_id');
    END IF;

    SELECT coalesce(jsonb_object_agg(kind, n), '{}'::jsonb) INTO v_by_kind
      FROM (SELECT kind, count(*) AS n FROM amr.action_events
             WHERE install_id = ANY(v_installs) AND occurred_at BETWEEN v_from AND v_to
             GROUP BY kind) k;

    SELECT coalesce(jsonb_object_agg(level, n), '{}'::jsonb) INTO v_by_level
      FROM (SELECT level, count(*) AS n FROM amr.action_events
             WHERE install_id = ANY(v_installs) AND occurred_at BETWEEN v_from AND v_to
             GROUP BY level) l;

    SELECT coalesce(jsonb_agg(DISTINCT kind), '[]'::jsonb) INTO v_avail
      FROM amr.action_events
     WHERE install_id = ANY(v_installs) AND occurred_at BETWEEN v_from AND v_to;

    SELECT value INTO v_expected FROM amr.settings WHERE key = 'event_kinds';
    v_expected := coalesce(v_expected, '[]'::jsonb);

    SELECT min(occurred_at), max(occurred_at), count(DISTINCT session_id)
      INTO v_first, v_last, v_sessions
      FROM amr.action_events
     WHERE install_id = ANY(v_installs);

    -- Row shaping, so the Console never re-derives these.
    SELECT coalesce(jsonb_agg(r ORDER BY (r ->> 'occurred_at'), (r ->> 'id')), '[]'::jsonb) INTO v_rows
      FROM (
        SELECT jsonb_build_object(
            'id',               e ->> 'event_id',
            'install_id',       e ->> 'install_id',
            'device_label',     coalesce(nullif(d.computer_name, ''), nullif(i.computer_name, ''), 'Unknown device'),
            'occurred_at',      e ->> 'occurred_at',
            'received_at',      e ->> 'received_at',
            'kind',             e ->> 'kind',
            'category',         e ->> 'category',
            'area',             e ->> 'area',
            'target',           e ->> 'target',
            'status',           e ->> 'status',
            'duration_ms',      CASE WHEN e ->> 'duration_ms' ~ '^-?[0-9]+$' THEN (e ->> 'duration_ms')::bigint END,
            'level',            e ->> 'level',
            'title',            CASE e ->> 'kind'
                                  WHEN 'session.summary'      THEN 'Session'
                                  WHEN 'ui.tab'               THEN 'Tab: ' || coalesce(e ->> 'target', '')
                                  WHEN 'ui.button'            THEN 'Button: ' || coalesce(e ->> 'target', '')
                                  WHEN 'files.cleanup'        THEN 'Cleanup'
                                  WHEN 'files.delete'         THEN (CASE WHEN e ->> 'status' = 'failed' THEN 'Could not delete: ' ELSE 'Deleted: ' END) || coalesce(e ->> 'target', '')
                                  WHEN 'drivers.search'       THEN 'Driver search'
                                  WHEN 'drivers.scan'         THEN 'Driver scan'
                                  WHEN 'drivers.install'      THEN 'Driver install: ' || coalesce(e ->> 'target', '')
                                  WHEN 'drivers.rollback'     THEN 'Driver rollback: ' || coalesce(e ->> 'target', '')
                                  WHEN 'install.app'          THEN 'Install: ' || coalesce(e ->> 'target', '')
                                  WHEN 'uninstall.app'        THEN 'Uninstall: ' || coalesce(e ->> 'target', '')
                                  WHEN 'install.downloads'    THEN 'Downloads'
                                  WHEN 'download.file'        THEN 'Download: ' || coalesce(e ->> 'target', '')
                                  WHEN 'export.file'          THEN 'Export: ' || coalesce(e ->> 'target', '')
                                  WHEN 'tweak.apply'          THEN 'Tweak: ' || coalesce(e ->> 'target', '')
                                  WHEN 'tweak.no_change'      THEN 'Tweaks already applied'
                                  WHEN 'settings.change'      THEN 'Setting: ' || coalesce(e ->> 'target', '')
                                  WHEN 'system.restore_point' THEN 'Restore point'
                                  WHEN 'data.wipe'            THEN 'Data wipe'
                                  WHEN 'log.error'            THEN coalesce(e ->> 'area', 'Log') || ' ' || coalesce(lower(e ->> 'level'), 'error')
                                  ELSE e ->> 'kind'
                                END,
            'message',          coalesce(e -> 'detail' ->> 'message', e ->> 'error_message'),
            'error_code',       e ->> 'error_code',
            'error_message',    e ->> 'error_message',
            'action_id',        e ->> 'action_id',
            'parent_action_id', e ->> 'parent_action_id',
            'utility_version',  e ->> 'utility_version',
            'schema_version',   e ->> 'schema_version',
            'session_id',       e ->> 'session_id',
            'launch_id',        e ->> 'launch_id',
            'batch_id',         e ->> 'batch_id',
            'item_count',       CASE WHEN e ->> 'item_count' ~ '^-?[0-9]+$' THEN (e ->> 'item_count')::bigint END,
            'size_bytes',       CASE WHEN e ->> 'size_bytes' ~ '^-?[0-9]+$' THEN (e ->> 'size_bytes')::bigint END,
            'detail',           e -> 'detail'
        ) AS r
          FROM jsonb_array_elements(v_raw) e
          LEFT JOIN amr.installs i ON i.install_id = (e ->> 'install_id')::uuid
          LEFT JOIN amr.devices  d ON d.install_id = (e ->> 'install_id')::uuid
      ) s;

    RETURN jsonb_build_object(
        'ok', true,
        'status', 200,
        'generated_at', now(),
        'window', jsonb_build_object('from', v_from, 'to', v_to),
        'rows', v_rows,
        'next_cursor', v_next,
        'counts', jsonb_build_object('total', coalesce(v_total, 0), 'by_kind', v_by_kind, 'by_level', v_by_level),
        'coverage', jsonb_build_object(
            'kinds_available', v_avail,
            'kinds_expected_but_absent', coalesce((
                SELECT jsonb_agg(k ORDER BY k) FROM jsonb_array_elements_text(v_expected) k
                 WHERE k NOT IN (SELECT jsonb_array_elements_text(v_avail))), '[]'::jsonb),
            'first_event_at', v_first,
            'last_event_at', v_last,
            'sessions', coalesce(v_sessions, 0))
    );
EXCEPTION WHEN others THEN
    RETURN jsonb_build_object('ok', false, 'status', 500, 'error', 'read_failed', 'detail', left(SQLERRM, 200));
END
$function$;

-- =====================================================================
-- read_action_events: one install, authenticated by its install secret.
-- Read only, same envelope as admin_events.
-- =====================================================================
CREATE OR REPLACE FUNCTION amr.read_action_events(
    p_install_id uuid,
    p_secret     text,
    p_from       timestamptz DEFAULT NULL,
    p_to         timestamptz DEFAULT NULL,
    p_kinds      jsonb       DEFAULT NULL,
    p_levels     jsonb       DEFAULT NULL,
    p_q          text        DEFAULT NULL,
    p_limit      integer     DEFAULT 200,
    p_cursor     text        DEFAULT NULL
) RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'amr', 'pg_catalog', 'pg_temp'
AS $function$
DECLARE
    v_hash text;
BEGIN
    IF p_install_id IS NULL OR coalesce(p_secret, '') !~ '^[0-9a-f]{64}$' THEN
        RETURN jsonb_build_object('ok', false, 'status', 400, 'error', 'invalid_request');
    END IF;
    SELECT secret_hash INTO v_hash FROM amr.installs WHERE install_id = p_install_id;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('ok', false, 'status', 403, 'error', 'unknown_install');
    END IF;
    IF v_hash <> amr.sha256_hex(lower(p_secret)) THEN
        RETURN jsonb_build_object('ok', false, 'status', 403, 'error', 'invalid_install_secret');
    END IF;
    RETURN amr.admin_events(p_install := p_install_id, p_from := p_from, p_to := p_to,
                            p_kinds := p_kinds, p_levels := p_levels, p_q := p_q,
                            p_limit := p_limit, p_cursor := p_cursor);
END
$function$;

COMMIT;

-- fix: numeric casts in amr.admin_events

CREATE OR REPLACE FUNCTION amr.admin_events(
    p_install  uuid    DEFAULT NULL,
    p_device   text    DEFAULT NULL,
    p_from     timestamptz DEFAULT NULL,
    p_to       timestamptz DEFAULT NULL,
    p_kinds    jsonb   DEFAULT NULL,
    p_levels   jsonb   DEFAULT NULL,
    p_q        text    DEFAULT NULL,
    p_limit    integer DEFAULT 200,
    p_cursor   text    DEFAULT NULL
) RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'amr', 'pg_catalog', 'pg_temp'
AS $function$
DECLARE
    v_from      timestamptz := coalesce(p_from, now() - interval '24 hours');
    v_to        timestamptz := coalesce(p_to, now());
    v_limit     integer := least(greatest(coalesce(p_limit, 200), 1), 500);
    v_kinds     text[];
    v_levels    text[];
    v_cursor_ts timestamptz;
    v_cursor_id uuid;
    v_installs  uuid[];
    v_raw       jsonb;
    v_rows      jsonb;
    v_next      text;
    v_total     integer;
    v_by_kind   jsonb;
    v_by_level  jsonb;
    v_avail     jsonb;
    v_expected  jsonb;
    v_first     timestamptz;
    v_last      timestamptz;
    v_sessions  integer;
    v_has_more  boolean := false;
BEGIN
    IF v_to < v_from THEN
        RETURN jsonb_build_object('ok', false, 'status', 400, 'error', 'invalid_range');
    END IF;

    IF p_kinds IS NOT NULL AND jsonb_typeof(p_kinds) = 'array' THEN
        v_kinds := ARRAY(SELECT jsonb_array_elements_text(p_kinds));
    END IF;
    IF p_levels IS NOT NULL AND jsonb_typeof(p_levels) = 'array' THEN
        v_levels := ARRAY(SELECT jsonb_array_elements_text(p_levels));
    END IF;

    -- Which installs this read covers.
    IF p_install IS NOT NULL THEN
        v_installs := ARRAY[p_install];
    ELSIF coalesce(p_device, '') <> '' THEN
        SELECT array_agg(DISTINCT i.install_id) INTO v_installs
          FROM amr.installs i
          LEFT JOIN amr.devices d ON d.install_id = i.install_id
         WHERE coalesce(d.computer_name, i.computer_name, '') ILIKE '%' || p_device || '%'
            OR i.install_id::text ILIKE p_device || '%'
            OR coalesce(i.user_name, '') ILIKE '%' || p_device || '%';
    END IF;

    IF v_installs IS NULL THEN
        v_installs := ARRAY(SELECT install_id FROM amr.installs);
    END IF;

    -- Cursor: "<epoch micros>:<event uuid>".
    IF coalesce(p_cursor, '') ~ '^[0-9]{1,19}:[0-9a-fA-F-]{36}$' THEN
        v_cursor_ts := to_timestamp(split_part(p_cursor, ':', 1)::bigint / 1000000.0);
        v_cursor_id := split_part(p_cursor, ':', 2)::uuid;
    END IF;

    WITH f AS (
        SELECT e.*
          FROM amr.action_events e
         WHERE e.install_id = ANY(v_installs)
           AND e.occurred_at >= v_from
           AND e.occurred_at <= v_to
           AND (v_kinds IS NULL OR e.kind = ANY(v_kinds))
           AND (v_levels IS NULL OR e.level = ANY(v_levels))
           AND (coalesce(p_q, '') = ''
                OR e.kind ILIKE '%' || p_q || '%'
                OR coalesce(e.area, '') ILIKE '%' || p_q || '%'
                OR coalesce(e.target, '') ILIKE '%' || p_q || '%'
                OR coalesce(e.error_message, '') ILIKE '%' || p_q || '%'
                OR coalesce(e.detail ->> 'message', '') ILIKE '%' || p_q || '%')
    ), page AS (
        SELECT * FROM f
         WHERE v_cursor_ts IS NULL
            OR (occurred_at, event_id) < (v_cursor_ts, v_cursor_id)
         ORDER BY occurred_at DESC, event_id DESC
         LIMIT v_limit + 1
    )
    SELECT coalesce(jsonb_agg(to_jsonb(p) ORDER BY p.occurred_at DESC, p.event_id DESC) FILTER (WHERE p.rn <= v_limit), '[]'::jsonb),
           count(*) > v_limit,
           (SELECT count(*) FROM f)
      INTO v_raw, v_has_more, v_total
      FROM (SELECT page.*, row_number() OVER (ORDER BY page.occurred_at DESC, page.event_id DESC) AS rn FROM page) p;

    -- The page goes back oldest-first for the timeline; the cursor is the oldest row returned.
    SELECT coalesce(jsonb_agg(x ORDER BY (x ->> 'occurred_at'), (x ->> 'event_id')), '[]'::jsonb)
      INTO v_raw
      FROM jsonb_array_elements(v_raw) x;

    IF v_has_more AND jsonb_array_length(v_raw) > 0 THEN
        v_next := (extract(epoch FROM (v_raw -> 0 ->> 'occurred_at')::timestamptz) * 1000000)::bigint::text
                  || ':' || (v_raw -> 0 ->> 'event_id');
    END IF;

    SELECT coalesce(jsonb_object_agg(kind, n), '{}'::jsonb) INTO v_by_kind
      FROM (SELECT kind, count(*) AS n FROM amr.action_events
             WHERE install_id = ANY(v_installs) AND occurred_at BETWEEN v_from AND v_to
             GROUP BY kind) k;

    SELECT coalesce(jsonb_object_agg(level, n), '{}'::jsonb) INTO v_by_level
      FROM (SELECT level, count(*) AS n FROM amr.action_events
             WHERE install_id = ANY(v_installs) AND occurred_at BETWEEN v_from AND v_to
             GROUP BY level) l;

    SELECT coalesce(jsonb_agg(DISTINCT kind), '[]'::jsonb) INTO v_avail
      FROM amr.action_events
     WHERE install_id = ANY(v_installs) AND occurred_at BETWEEN v_from AND v_to;

    SELECT value INTO v_expected FROM amr.settings WHERE key = 'event_kinds';
    v_expected := coalesce(v_expected, '[]'::jsonb);

    SELECT min(occurred_at), max(occurred_at), count(DISTINCT session_id)
      INTO v_first, v_last, v_sessions
      FROM amr.action_events
     WHERE install_id = ANY(v_installs);

    -- Row shaping, so the Console never re-derives these.
    SELECT coalesce(jsonb_agg(r ORDER BY (r ->> 'occurred_at'), (r ->> 'id')), '[]'::jsonb) INTO v_rows
      FROM (
        SELECT jsonb_build_object(
            'id',               e ->> 'event_id',
            'install_id',       e ->> 'install_id',
            'device_label',     coalesce(nullif(d.computer_name, ''), nullif(i.computer_name, ''), 'Unknown device'),
            'occurred_at',      e ->> 'occurred_at',
            'received_at',      e ->> 'received_at',
            'kind',             e ->> 'kind',
            'category',         e ->> 'category',
            'area',             e ->> 'area',
            'target',           e ->> 'target',
            'status',           e ->> 'status',
            'duration_ms',      CASE WHEN e ->> 'duration_ms' ~ '^-?[0-9]+$' THEN (e ->> 'duration_ms')::bigint END,
            'level',            e ->> 'level',
            'title',            CASE e ->> 'kind'
                                  WHEN 'session.summary'      THEN 'Session'
                                  WHEN 'ui.tab'               THEN 'Tab: ' || coalesce(e ->> 'target', '')
                                  WHEN 'ui.button'            THEN 'Button: ' || coalesce(e ->> 'target', '')
                                  WHEN 'files.cleanup'        THEN 'Cleanup'
                                  WHEN 'files.delete'         THEN (CASE WHEN e ->> 'status' = 'failed' THEN 'Could not delete: ' ELSE 'Deleted: ' END) || coalesce(e ->> 'target', '')
                                  WHEN 'drivers.search'       THEN 'Driver search'
                                  WHEN 'drivers.scan'         THEN 'Driver scan'
                                  WHEN 'drivers.install'      THEN 'Driver install: ' || coalesce(e ->> 'target', '')
                                  WHEN 'drivers.rollback'     THEN 'Driver rollback: ' || coalesce(e ->> 'target', '')
                                  WHEN 'install.app'          THEN 'Install: ' || coalesce(e ->> 'target', '')
                                  WHEN 'uninstall.app'        THEN 'Uninstall: ' || coalesce(e ->> 'target', '')
                                  WHEN 'install.downloads'    THEN 'Downloads'
                                  WHEN 'download.file'        THEN 'Download: ' || coalesce(e ->> 'target', '')
                                  WHEN 'export.file'          THEN 'Export: ' || coalesce(e ->> 'target', '')
                                  WHEN 'tweak.apply'          THEN 'Tweak: ' || coalesce(e ->> 'target', '')
                                  WHEN 'tweak.no_change'      THEN 'Tweaks already applied'
                                  WHEN 'settings.change'      THEN 'Setting: ' || coalesce(e ->> 'target', '')
                                  WHEN 'system.restore_point' THEN 'Restore point'
                                  WHEN 'data.wipe'            THEN 'Data wipe'
                                  WHEN 'log.error'            THEN coalesce(e ->> 'area', 'Log') || ' ' || coalesce(lower(e ->> 'level'), 'error')
                                  ELSE e ->> 'kind'
                                END,
            'message',          coalesce(e -> 'detail' ->> 'message', e ->> 'error_message'),
            'error_code',       e ->> 'error_code',
            'error_message',    e ->> 'error_message',
            'action_id',        e ->> 'action_id',
            'parent_action_id', e ->> 'parent_action_id',
            'utility_version',  e ->> 'utility_version',
            'schema_version',   e ->> 'schema_version',
            'session_id',       e ->> 'session_id',
            'launch_id',        e ->> 'launch_id',
            'batch_id',         e ->> 'batch_id',
            'item_count',       CASE WHEN e ->> 'item_count' ~ '^-?[0-9]+$' THEN (e ->> 'item_count')::bigint END,
            'size_bytes',       CASE WHEN e ->> 'size_bytes' ~ '^-?[0-9]+$' THEN (e ->> 'size_bytes')::bigint END,
            'detail',           e -> 'detail'
        ) AS r
          FROM jsonb_array_elements(v_raw) e
          LEFT JOIN amr.installs i ON i.install_id = (e ->> 'install_id')::uuid
          LEFT JOIN amr.devices  d ON d.install_id = (e ->> 'install_id')::uuid
      ) s;

    RETURN jsonb_build_object(
        'ok', true,
        'status', 200,
        'generated_at', now(),
        'window', jsonb_build_object('from', v_from, 'to', v_to),
        'rows', v_rows,
        'next_cursor', v_next,
        'counts', jsonb_build_object('total', coalesce(v_total, 0), 'by_kind', v_by_kind, 'by_level', v_by_level),
        'coverage', jsonb_build_object(
            'kinds_available', v_avail,
            'kinds_expected_but_absent', coalesce((
                SELECT jsonb_agg(k ORDER BY k) FROM jsonb_array_elements_text(v_expected) k
                 WHERE k NOT IN (SELECT jsonb_array_elements_text(v_avail))), '[]'::jsonb),
            'first_event_at', v_first,
            'last_event_at', v_last,
            'sessions', coalesce(v_sessions, 0))
    );
EXCEPTION WHEN others THEN
    RETURN jsonb_build_object('ok', false, 'status', 500, 'error', 'read_failed', 'detail', left(SQLERRM, 200));
END
$function$;

-- 003: API tokens for the Console / model access, plus the token-scoped read surface.
BEGIN;

CREATE TABLE IF NOT EXISTS amr.api_tokens (
    id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    name          text NOT NULL,
    prefix        text NOT NULL,
    token_hash    text NOT NULL UNIQUE,
    install_ids   text[] NULL,               -- NULL means every install; an empty array means none
    include_paths boolean NOT NULL DEFAULT false,
    created_at    timestamptz NOT NULL DEFAULT now(),
    expires_at    timestamptz NOT NULL,
    last_used_at  timestamptz NULL,
    revoked_at    timestamptz NULL
);
CREATE INDEX IF NOT EXISTS idx_api_tokens_hash ON amr.api_tokens (token_hash);

CREATE TABLE IF NOT EXISTS amr.api_token_buckets (
    token_id uuid NOT NULL,
    bucket   timestamptz NOT NULL,
    requests integer NOT NULL DEFAULT 0,
    PRIMARY KEY (token_id, bucket)
);

CREATE OR REPLACE FUNCTION amr.api_mask_path(p_text text) RETURNS text
 LANGUAGE sql IMMUTABLE
AS $function$
    SELECT CASE
        WHEN p_text IS NULL THEN NULL
        WHEN p_text ~ '^[A-Za-z]:[\\/]' THEN regexp_replace(p_text, '^([A-Za-z]:)[\\/].*[\\/]([^\\/]+)$', '\1\...\\\2')
        WHEN p_text ~ '^/' THEN regexp_replace(p_text, '^/.*/([^/]+)$', '/.../\1')
        ELSE p_text
    END
$function$;

CREATE OR REPLACE FUNCTION amr.api_redact_row(p_row jsonb) RETURNS jsonb
 LANGUAGE sql IMMUTABLE
AS $function$
    SELECT p_row
        || jsonb_build_object('target', amr.api_mask_path(p_row ->> 'target'))
        || CASE WHEN jsonb_typeof(p_row -> 'detail') = 'object' THEN
             jsonb_build_object('detail', (
                 SELECT coalesce(jsonb_object_agg(key, CASE WHEN key IN ('path','folder','file','directory','target','packageFolder') THEN to_jsonb(amr.api_mask_path(value #>> '{}')) ELSE value END), '{}'::jsonb)
                   FROM jsonb_each(p_row -> 'detail')))
           ELSE '{}'::jsonb END
$function$;

CREATE OR REPLACE FUNCTION amr.api_scope_allows(p_scope jsonb, p_install uuid) RETURNS boolean
 LANGUAGE sql IMMUTABLE
AS $function$
    SELECT CASE
        WHEN p_scope IS NULL THEN false
        WHEN coalesce((p_scope ->> 'all')::boolean, false) THEN true
        WHEN p_install IS NULL THEN false
        ELSE (p_scope -> 'install_ids') @> to_jsonb(ARRAY[p_install::text])
    END
$function$;

CREATE OR REPLACE FUNCTION amr.api_token_create(
    p_name text, p_prefix text, p_hash text, p_scope jsonb,
    p_include_paths boolean DEFAULT false, p_expires_at timestamptz DEFAULT NULL
) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'amr','pg_catalog','pg_temp'
AS $function$
DECLARE
    v_all boolean := coalesce((p_scope ->> 'all')::boolean, false);
    v_ids text[] := NULL;
    v_expires timestamptz := coalesce(p_expires_at, now() + interval '30 days');
    v_id uuid;
    v_created timestamptz;
BEGIN
    IF coalesce(trim(p_name), '') = '' OR length(p_name) > 80 THEN
        RETURN jsonb_build_object('ok', false, 'status', 400, 'error', 'invalid_name');
    END IF;
    IF coalesce(p_hash, '') !~ '^[0-9a-f]{64}$' OR coalesce(p_prefix, '') !~ '^amr_pat_[A-Za-z0-9_-]{4,16}$' THEN
        RETURN jsonb_build_object('ok', false, 'status', 400, 'error', 'invalid_token_material');
    END IF;
    IF v_expires <= now() THEN
        RETURN jsonb_build_object('ok', false, 'status', 400, 'error', 'expiry_in_past');
    END IF;
    IF v_expires > now() + interval '365 days' THEN
        RETURN jsonb_build_object('ok', false, 'status', 400, 'error', 'expiry_too_far');
    END IF;
    IF NOT v_all THEN
        SELECT coalesce(array_agg(value), ARRAY[]::text[]) INTO v_ids
          FROM jsonb_array_elements_text(coalesce(p_scope -> 'install_ids', '[]'::jsonb)) AS value;
        -- an empty list stays empty: it can read nothing, it never widens to everything
        IF EXISTS (SELECT 1 FROM unnest(v_ids) AS v WHERE v !~ '^[0-9a-fA-F-]{36}$') THEN
            RETURN jsonb_build_object('ok', false, 'status', 400, 'error', 'invalid_install_id');
        END IF;
        IF EXISTS (SELECT 1 FROM unnest(v_ids) AS v WHERE NOT EXISTS (SELECT 1 FROM amr.installs i WHERE i.install_id::text = lower(v))) THEN
            RETURN jsonb_build_object('ok', false, 'status', 400, 'error', 'unknown_install_id');
        END IF;
        v_ids := ARRAY(SELECT lower(v) FROM unnest(v_ids) AS v);
    END IF;
    INSERT INTO amr.api_tokens (name, prefix, token_hash, install_ids, include_paths, expires_at)
    VALUES (trim(p_name), p_prefix, p_hash, v_ids, coalesce(p_include_paths, false), v_expires)
    RETURNING id, created_at INTO v_id, v_created;
    RETURN jsonb_build_object('ok', true, 'status', 200, 'id', v_id, 'name', trim(p_name), 'created_at', v_created,
                              'scope', CASE WHEN v_all THEN jsonb_build_object('all', true) ELSE jsonb_build_object('install_ids', to_jsonb(v_ids)) END,
                              'include_paths', coalesce(p_include_paths, false), 'expires_at', v_expires);
END
$function$;

CREATE OR REPLACE FUNCTION amr.api_token_list() RETURNS jsonb
 LANGUAGE sql SECURITY DEFINER SET search_path TO 'amr','pg_catalog','pg_temp'
AS $function$
    SELECT jsonb_build_object('ok', true, 'status', 200, 'tokens', coalesce(jsonb_agg(jsonb_build_object(
        'id', t.id, 'name', t.name, 'prefix', t.prefix,
        'scope', CASE WHEN t.install_ids IS NULL THEN jsonb_build_object('all', true) ELSE jsonb_build_object('install_ids', to_jsonb(t.install_ids)) END,
        'include_paths', t.include_paths, 'created_at', t.created_at, 'last_used_at', t.last_used_at,
        'expires_at', t.expires_at, 'revoked_at', t.revoked_at) ORDER BY t.created_at DESC), '[]'::jsonb))
    FROM amr.api_tokens t
$function$;

CREATE OR REPLACE FUNCTION amr.api_token_revoke(p_id uuid) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'amr','pg_catalog','pg_temp'
AS $function$
DECLARE
    v_revoked timestamptz;
BEGIN
    UPDATE amr.api_tokens SET revoked_at = coalesce(revoked_at, now()) WHERE id = p_id RETURNING revoked_at INTO v_revoked;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('ok', false, 'status', 404, 'error', 'unknown_token');
    END IF;
    RETURN jsonb_build_object('ok', true, 'status', 200, 'id', p_id, 'revoked_at', v_revoked);
END
$function$;

CREATE OR REPLACE FUNCTION amr.api_token_touch(p_hash text, p_limit integer DEFAULT 120) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'amr','pg_catalog','pg_temp'
AS $function$
DECLARE
    t amr.api_tokens%ROWTYPE;
    v_bucket timestamptz := date_trunc('minute', now());
    v_count integer;
    v_retry integer;
BEGIN
    IF coalesce(p_hash, '') !~ '^[0-9a-f]{64}$' THEN
        RETURN jsonb_build_object('ok', false, 'status', 401, 'error', 'invalid_token');
    END IF;
    SELECT * INTO t FROM amr.api_tokens WHERE token_hash = p_hash;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('ok', false, 'status', 401, 'error', 'invalid_token');
    END IF;
    IF t.revoked_at IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'status', 401, 'error', 'token_revoked');
    END IF;
    IF t.expires_at <= now() THEN
        RETURN jsonb_build_object('ok', false, 'status', 401, 'error', 'token_expired');
    END IF;
    INSERT INTO amr.api_token_buckets (token_id, bucket, requests) VALUES (t.id, v_bucket, 1)
    ON CONFLICT (token_id, bucket) DO UPDATE SET requests = amr.api_token_buckets.requests + 1
    RETURNING requests INTO v_count;
    IF v_count > coalesce(p_limit, 120) THEN
        v_retry := greatest(1, 60 - extract(second FROM now())::integer);
        RETURN jsonb_build_object('ok', false, 'status', 429, 'error', 'rate_limited', 'retry_after', v_retry);
    END IF;
    UPDATE amr.api_tokens SET last_used_at = now()
     WHERE id = t.id AND (last_used_at IS NULL OR last_used_at < now() - interval '1 minute');
    RETURN jsonb_build_object('ok', true, 'status', 200, 'token_id', t.id,
        'scope', CASE WHEN t.install_ids IS NULL THEN jsonb_build_object('all', true) ELSE jsonb_build_object('install_ids', to_jsonb(t.install_ids)) END,
        'include_paths', t.include_paths);
END
$function$;

CREATE OR REPLACE FUNCTION amr.api_events(
    p_scope jsonb, p_install uuid DEFAULT NULL, p_device text DEFAULT NULL,
    p_from timestamptz DEFAULT NULL, p_to timestamptz DEFAULT NULL,
    p_kinds jsonb DEFAULT NULL, p_levels jsonb DEFAULT NULL, p_q text DEFAULT NULL,
    p_limit integer DEFAULT 100, p_cursor text DEFAULT NULL, p_redact boolean DEFAULT true
) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'amr','pg_catalog','pg_temp'
AS $function$
DECLARE
    v_result jsonb;
BEGIN
    IF NOT amr.api_scope_allows(p_scope, p_install) THEN
        RETURN jsonb_build_object('ok', false, 'status', 403, 'error', 'outside_scope');
    END IF;
    v_result := amr.admin_events(p_install := p_install, p_device := p_device, p_from := p_from, p_to := p_to,
                                 p_kinds := p_kinds, p_levels := p_levels, p_q := p_q, p_limit := p_limit, p_cursor := p_cursor);
    IF v_result ->> 'ok' IS DISTINCT FROM 'true' THEN
        RETURN v_result;
    END IF;
    IF coalesce(p_redact, true) THEN
        v_result := v_result || jsonb_build_object('rows', coalesce((
            SELECT jsonb_agg(amr.api_redact_row(r)) FROM jsonb_array_elements(v_result -> 'rows') AS r), '[]'::jsonb));
    END IF;
    RETURN v_result;
END
$function$;

CREATE OR REPLACE FUNCTION amr.api_devices(p_scope jsonb) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'amr','pg_catalog','pg_temp'
AS $function$
DECLARE
    v jsonb;
BEGIN
    SELECT coalesce(jsonb_agg(jsonb_build_object(
        'install_id', i.install_id,
        'device_label', coalesce(nullif(d.computer_name,''), nullif(i.computer_name,''), 'Unknown device'),
        'user_name', coalesce(nullif(d.user_name,''), nullif(i.user_name,'')),
        'manufacturer', d.manufacturer, 'model', d.model, 'os_caption', d.os_caption,
        'first_seen_at', i.first_seen_at, 'last_seen_at', i.last_seen_at,
        'launcher_version', i.launcher_version,
        'events', (SELECT count(*) FROM amr.action_events e WHERE e.install_id = i.install_id),
        'last_event_at', (SELECT max(occurred_at) FROM amr.action_events e WHERE e.install_id = i.install_id)
    ) ORDER BY i.last_seen_at DESC), '[]'::jsonb) INTO v
    FROM amr.installs i LEFT JOIN amr.devices d ON d.install_id = i.install_id
    WHERE coalesce((p_scope ->> 'all')::boolean, false)
       OR i.install_id::text IN (SELECT jsonb_array_elements_text(coalesce(p_scope -> 'install_ids', '[]'::jsonb)));
    RETURN jsonb_build_object('ok', true, 'status', 200, 'devices', v);
END
$function$;

CREATE OR REPLACE FUNCTION amr.api_digest(
    p_scope jsonb, p_install uuid DEFAULT NULL, p_from timestamptz DEFAULT NULL, p_to timestamptz DEFAULT NULL,
    p_redact boolean DEFAULT true
) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'amr','pg_catalog','pg_temp'
AS $function$
DECLARE
    v_from timestamptz := coalesce(p_from, now() - interval '24 hours');
    v_to timestamptz := coalesce(p_to, now());
    v_rows jsonb;
    v_counts jsonb;
BEGIN
    IF NOT amr.api_scope_allows(p_scope, p_install) THEN
        RETURN jsonb_build_object('ok', false, 'status', 403, 'error', 'outside_scope');
    END IF;
    WITH scoped AS (
        SELECT e.*, coalesce(nullif(d.computer_name,''), nullif(i.computer_name,''), 'Unknown device') AS device_label
          FROM amr.action_events e
          JOIN amr.installs i ON i.install_id = e.install_id
          LEFT JOIN amr.devices d ON d.install_id = e.install_id
         WHERE e.occurred_at >= v_from AND e.occurred_at <= v_to
           AND (p_install IS NULL OR e.install_id = p_install)
           AND (coalesce((p_scope ->> 'all')::boolean, false) OR e.install_id::text IN (SELECT jsonb_array_elements_text(coalesce(p_scope -> 'install_ids','[]'::jsonb))))
    ), families AS (
        SELECT kind, area, level,
               md5(kind || '|' || coalesce(area,'') || '|' || coalesce(level,'') || '|' || coalesce(signature, '')) AS family_key,
               count(*) AS n, min(occurred_at) AS first_at, max(occurred_at) AS last_at
          FROM (SELECT s.*, regexp_replace(regexp_replace(regexp_replace(regexp_replace(
                        coalesce(nullif(s.error_message,''), nullif(s.target,''), s.kind),
                        '[A-Za-z]:\\\\[^ ]*', '<path>', 'g'),
                        '#[0-9a-fA-F]{3,8}', '<colour>', 'g'),
                        '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}', '<guid>', 'g'),
                        '\\m[0-9]+\\M', '#', 'g') AS signature
                  FROM scoped s) x
         GROUP BY kind, area, level, md5(kind || '|' || coalesce(area,'') || '|' || coalesce(level,'') || '|' || coalesce(signature, ''))
    ), ranked AS (
        SELECT f.*, row_number() OVER (ORDER BY f.n DESC, f.last_at DESC) AS rn FROM families f
    )
    SELECT coalesce(jsonb_agg(jsonb_build_object(
        'family_key', r.family_key, 'kind', r.kind, 'area', r.area, 'level', r.level,
        'count', r.n, 'first_at', r.first_at, 'last_at', r.last_at,
        'sample', (SELECT amr.api_redact_row(to_jsonb(t)) FROM (
             SELECT e.event_id AS id, e.occurred_at, e.kind, e.area, e.level, e.status, e.target, e.detail, e.error_code, e.error_message
               FROM scoped e
              WHERE e.kind = r.kind AND coalesce(e.area,'') = coalesce(r.area,'') AND coalesce(e.level,'') = coalesce(r.level,'')
              ORDER BY e.occurred_at DESC LIMIT 1) t)
    ) ORDER BY r.n DESC), '[]'::jsonb) INTO v_rows
    FROM ranked r WHERE r.rn <= 25;

    SELECT jsonb_build_object(
        'events', (SELECT count(*) FROM scoped),
        'devices', (SELECT count(DISTINCT install_id) FROM scoped),
        'errors', (SELECT count(*) FROM scoped WHERE level = 'error'),
        'warnings', (SELECT count(*) FROM scoped WHERE level = 'warning'),
        'first_at', (SELECT min(occurred_at) FROM scoped),
        'last_at', (SELECT max(occurred_at) FROM scoped),
        'kinds', (SELECT coalesce(jsonb_object_agg(kind, n), '{}'::jsonb) FROM (SELECT kind, count(*) n FROM scoped GROUP BY kind) k)
    ) INTO v_counts;

    RETURN jsonb_build_object('ok', true, 'status', 200, 'window', jsonb_build_object('from', v_from, 'to', v_to),
                              'counts', v_counts, 'families', v_rows);
END
$function$;

CREATE OR REPLACE FUNCTION amr.api_schema_doc() RETURNS jsonb
 LANGUAGE sql SECURITY DEFINER SET search_path TO 'amr','pg_catalog','pg_temp'
AS $function$
    SELECT jsonb_build_object(
        'ok', true, 'status', 200, 'schema_version', 2,
        'kinds', coalesce((SELECT value FROM amr.settings WHERE key = 'event_kinds'), '[]'::jsonb),
        'areas', coalesce((SELECT jsonb_agg(DISTINCT area) FROM amr.action_events WHERE area IS NOT NULL), '[]'::jsonb),
        'levels', jsonb_build_array('info','warning','error'),
        'statuses', coalesce((SELECT jsonb_agg(DISTINCT status) FROM amr.action_events WHERE status IS NOT NULL), '[]'::jsonb),
        'fields', jsonb_build_object(
            'occurred_at','when the action happened, UTC', 'kind','the action type', 'area','the part of the app',
            'status','started, succeeded, partial, failed, blocked, no_results, nothing_to_do',
            'level','info, warning or error, derived from status', 'title','human summary',
            'target','the file, device, app or query the action touched',
            'duration_ms','how long it took', 'item_count','files, rows, results or devices affected',
            'size_bytes','bytes downloaded or written', 'action_id','shared by a start and its finish',
            'parent_action_id','the bigger action this belongs to', 'error_code','short machine code',
            'error_message','the real message', 'detail','free-form object, kind specific'))
$function$;

REVOKE ALL ON FUNCTION amr.api_token_create(text,text,text,jsonb,boolean,timestamptz) FROM PUBLIC;
REVOKE ALL ON FUNCTION amr.api_token_list() FROM PUBLIC;
REVOKE ALL ON FUNCTION amr.api_token_revoke(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION amr.api_token_touch(text,integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION amr.api_events(jsonb,uuid,text,timestamptz,timestamptz,jsonb,jsonb,text,integer,text,boolean) FROM PUBLIC;
REVOKE ALL ON FUNCTION amr.api_devices(jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION amr.api_digest(jsonb,uuid,timestamptz,timestamptz,boolean) FROM PUBLIC;
REVOKE ALL ON FUNCTION amr.api_schema_doc() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION amr.api_token_create(text,text,text,jsonb,boolean,timestamptz) TO amr_worker, amr_reader;
GRANT EXECUTE ON FUNCTION amr.api_token_list() TO amr_worker, amr_reader;
GRANT EXECUTE ON FUNCTION amr.api_token_revoke(uuid) TO amr_worker, amr_reader;
GRANT EXECUTE ON FUNCTION amr.api_token_touch(text,integer) TO amr_worker, amr_reader;
GRANT EXECUTE ON FUNCTION amr.api_events(jsonb,uuid,text,timestamptz,timestamptz,jsonb,jsonb,text,integer,text,boolean) TO amr_worker, amr_reader;
GRANT EXECUTE ON FUNCTION amr.api_devices(jsonb) TO amr_worker, amr_reader;
GRANT EXECUTE ON FUNCTION amr.api_digest(jsonb,uuid,timestamptz,timestamptz,boolean) TO amr_worker, amr_reader;
GRANT EXECUTE ON FUNCTION amr.api_schema_doc() TO amr_worker, amr_reader;

COMMIT;

-- fix: api_digest column references (action_events has no message/title/id)

CREATE OR REPLACE FUNCTION amr.api_digest(p_scope jsonb, p_install uuid DEFAULT NULL::uuid, p_from timestamptz DEFAULT NULL::timestamptz, p_to timestamptz DEFAULT NULL::timestamptz, p_redact boolean DEFAULT true)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'amr','pg_catalog','pg_temp'
AS $function$
DECLARE
    v_from timestamptz := coalesce(p_from, now() - interval '24 hours');
    v_to   timestamptz := coalesce(p_to, now());
    v_rows jsonb;
    v_counts jsonb;
BEGIN
    IF NOT amr.api_scope_allows(p_scope, p_install) THEN
        RETURN jsonb_build_object('ok', false, 'status', 403, 'error', 'outside_scope');
    END IF;

    WITH scoped AS (
        SELECT e.*, coalesce(nullif(d.computer_name,''), nullif(i.computer_name,''), 'Unknown device') AS device_label
          FROM amr.action_events e
          JOIN amr.installs i ON i.install_id = e.install_id
          LEFT JOIN amr.devices d ON d.install_id = e.install_id
         WHERE e.occurred_at >= v_from AND e.occurred_at <= v_to
           AND (p_install IS NULL OR e.install_id = p_install)
           AND (coalesce((p_scope ->> 'all')::boolean, false)
                OR e.install_id::text IN (SELECT jsonb_array_elements_text(coalesce(p_scope -> 'install_ids','[]'::jsonb))))
    ), families AS (
        SELECT kind, area, level,
               md5(kind || '|' || coalesce(area,'') || '|' || coalesce(level,'') || '|' || coalesce(signature,'')) AS family_key,
               count(*) AS n, min(occurred_at) AS first_at, max(occurred_at) AS last_at
          FROM (SELECT s.*, regexp_replace(regexp_replace(regexp_replace(regexp_replace(
                        coalesce(nullif(s.error_message,''), nullif(s.target,''), s.kind),
                        '[A-Za-z]:\\\\[^ ]*', '<path>', 'g'),
                        '#[0-9a-fA-F]{3,8}', '<colour>', 'g'),
                        '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}', '<guid>', 'g'),
                        '\\m[0-9]+\\M', '#', 'g') AS signature
                  FROM scoped s) x
         GROUP BY kind, area, level, md5(kind || '|' || coalesce(area,'') || '|' || coalesce(level,'') || '|' || coalesce(signature,''))
    ), ranked AS (
        SELECT f.*, row_number() OVER (ORDER BY f.n DESC, f.last_at DESC) AS rn FROM families f
    )
    SELECT coalesce(jsonb_agg(jsonb_build_object(
        'family_key', r.family_key, 'kind', r.kind, 'area', r.area, 'level', r.level,
        'count', r.n, 'first_at', r.first_at, 'last_at', r.last_at,
        'sample', (SELECT amr.api_redact_row(to_jsonb(t)) FROM (
             SELECT e.event_id AS id, e.occurred_at, e.kind, e.area, e.level, e.status, e.target, e.detail, e.error_code, e.error_message
               FROM scoped e
              WHERE e.kind = r.kind AND coalesce(e.area,'') = coalesce(r.area,'') AND coalesce(e.level,'') = coalesce(r.level,'')
              ORDER BY e.occurred_at DESC LIMIT 1) t)
    ) ORDER BY r.n DESC), '[]'::jsonb) INTO v_rows
    FROM ranked r WHERE r.rn <= 25;

    SELECT jsonb_build_object(
        'events', count(*),
        'devices', count(DISTINCT install_id),
        'errors', count(*) FILTER (WHERE level = 'error'),
        'warnings', count(*) FILTER (WHERE level = 'warning'),
        'first_at', min(occurred_at),
        'last_at', max(occurred_at),
        'kinds', coalesce(jsonb_object_agg(kind, n), '{}'::jsonb)
    ) INTO v_counts
    FROM (SELECT e.*, count(*) OVER (PARTITION BY e.kind) AS n
            FROM amr.action_events e
            JOIN amr.installs i ON i.install_id = e.install_id
           WHERE e.occurred_at >= v_from AND e.occurred_at <= v_to
             AND (p_install IS NULL OR e.install_id = p_install)
             AND (coalesce((p_scope ->> 'all')::boolean, false)
                  OR e.install_id::text IN (SELECT jsonb_array_elements_text(coalesce(p_scope -> 'install_ids','[]'::jsonb))))) q;

    RETURN jsonb_build_object('ok', true, 'status', 200, 'window', jsonb_build_object('from', v_from, 'to', v_to),
                              'counts', v_counts, 'families', v_rows);
END
$function$;
