-- 04_alerts.sql: 0.2.0 family alerts on the corruption_scope channel.
--
-- The damaged-relation alert reads the recorded history; these cases write history rows directly for
-- relations created here, so the alert functions cannot tell the difference. The checksum alert needs
-- a real failed read and is tested in the damaged cluster (test/cluster/damage.sql); here it must stay
-- silent on a healthy server. The payloads are the real NOTIFYs, captured by a listening dblink
-- session, so this file runs in autocommit. What it creates it drops.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS dblink;

DO $$
BEGIN
    BEGIN PERFORM dblink_disconnect('cs_listen'); EXCEPTION WHEN OTHERS THEN NULL; END;
END $$;
DROP TABLE IF EXISTS cs_al_t;
DELETE FROM corruption_scope_alert;
DELETE FROM corruption_scope_history;

SELECT plan(19);

CREATE TABLE cs_al_t (id int PRIMARY KEY);
SELECT 'damage in relation ' || 'cs_al_t_pkey'::regclass::oid AS pkey_subject,
       'damage in relation ' || 'cs_al_t'::regclass::oid AS table_subject,
       'cs_al_t_pkey'::regclass::oid AS pkey_oid \gset

CREATE FUNCTION pg_temp.rec(p_rel regclass, p_state text, p_detail text, p_blocks bigint[] DEFAULT NULL,
                            p_check text DEFAULT 'bt_index_check')
RETURNS void LANGUAGE sql AS $$
    INSERT INTO corruption_scope_history (started_at, finished_at, relid, relname, relkind, amname,
        check_used, state, blocks, sqlstate, detail, server_version)
    SELECT clock_timestamp(), clock_timestamp(), c.oid, format('%I.%I', n.nspname, c.relname), c.relkind,
           NULL, p_check, p_state, p_blocks, CASE WHEN p_state = 'damaged' THEN 'XX001' END, p_detail,
           current_setting('server_version_num')::int
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.oid = p_rel;
$$;

SELECT dblink_connect('cs_listen', 'dbname=' || current_database());
SELECT dblink_exec('cs_listen', 'LISTEN corruption_scope');
CREATE TEMP TABLE cs_payloads (notify_name text, be_pid integer, extra text);
CREATE FUNCTION pg_temp.collect(p_event text, p_subject text) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
    v jsonb;
BEGIN
    FOR i IN 1..100 LOOP
        INSERT INTO cs_payloads SELECT * FROM dblink_get_notify('cs_listen');
        SELECT extra::jsonb INTO v FROM cs_payloads
         WHERE extra::jsonb ->> 'event' = p_event AND extra::jsonb ->> 'subject' = p_subject
         LIMIT 1;
        EXIT WHEN v IS NOT NULL;
        PERFORM pg_sleep(0.05);
    END LOOP;
    RETURN v;
END $$;

SELECT is(corruption_scope_notify(), 0::bigint, 'a healthy server with no recorded damage sends nothing');
SELECT throws_ok($$SELECT corruption_scope_notify('0')$$, '22023', NULL, 'a zero window is refused');

-- A clean check, then a damaged one: one onset.
SELECT pg_temp.rec('cs_al_t_pkey', 'nothing found', 'bt_index_check raised nothing');
SELECT is(corruption_scope_notify(), 0::bigint, 'a clean check sends nothing');
SELECT pg_temp.rec('cs_al_t_pkey', 'damaged',
    'the index does not match its table: a table row has no matching index entry, and the pages read without error: heap tuple (0,1) from table "cs_al_t" lacks matching index tuple within index "cs_al_t_pkey"');
SELECT is(corruption_scope_notify(), 1::bigint, 'the latest check found damage: one onset');
SELECT is(corruption_scope_notify(), 0::bigint, 'the same damage is not sent twice');

CREATE TEMP TABLE p_on AS SELECT pg_temp.collect('alerting', :'pkey_subject') AS p;
SELECT ok((SELECT p ?& ARRAY['tool', 'channel', 'event', 'subject', 'sampled_at'] FROM p_on),
    'the onset has the five family keys');
SELECT is((SELECT p ->> 'tool' || '/' || (p ->> 'channel') FROM p_on), 'pg_corruption_scope/corruption_scope',
    'tool and channel name the extension and its channel');
SELECT ok((SELECT p ? 'previous_level' AND p -> 'previous_level' = 'null'::jsonb AND (p ->> 'level')::int = 1 FROM p_on),
    'an onset carries level 1 and previous_level null');
SELECT is((SELECT p ->> 'finding' FROM p_on), 'index does not match its table',
    'the finding names the kind of damage');
SELECT is((SELECT (p ->> 'relid')::oid FROM p_on), :'pkey_oid'::oid, 'the relation is named by its OID');
SELECT ok((SELECT NOT (p::text LIKE '%heap tuple%') AND NOT (p::text LIKE '%cs_al_t%') FROM p_on),
    'neither the amcheck message nor the relation name is sent');
SELECT ok((SELECT length(p::text) < 7999 FROM p_on), 'the payload is under the NOTIFY ceiling');

-- A check that could not run does not clear; a clean one does, once.
SELECT pg_temp.rec('cs_al_t_pkey', 'not established', 'gave up waiting for a lock (lock_timeout): x');
SELECT is(corruption_scope_notify_resolved(), 0::bigint, 'a check that could not run does not clear');
SELECT pg_temp.rec('cs_al_t_pkey', 'nothing found', 'bt_index_check raised nothing');
SELECT is(corruption_scope_notify_resolved(), 1::bigint, 'a later clean check clears');
SELECT is(corruption_scope_notify_resolved(), 0::bigint, 'a clear is sent once');
CREATE TEMP TABLE p_clr AS SELECT pg_temp.collect('cleared', :'pkey_subject') AS p;
SELECT ok((SELECT NOT (p ? 'previous_level') AND p ->> 'reason' = 'a later check found nothing' FROM p_clr),
    'the cleared payload omits previous_level and gives the reason');

-- A damaged relation that is dropped clears as gone.
SELECT pg_temp.rec('cs_al_t', 'damaged', 'the page failed verification when read: invalid page in block 7 of relation base/1/2',
                   ARRAY[7]::bigint[], 'verify_heapam');
SELECT is(corruption_scope_notify(), 1::bigint, 'a damaged table sends one onset');
DROP TABLE cs_al_t;
SELECT is(corruption_scope_notify_resolved(), 1::bigint, 'a dropped relation clears');
CREATE TEMP TABLE p_gone AS SELECT pg_temp.collect('cleared', :'table_subject') AS p;
SELECT is((SELECT p ->> 'reason' FROM p_gone), 'the relation is gone', 'and says it is gone');

SELECT dblink_disconnect('cs_listen');
DELETE FROM corruption_scope_alert;
DELETE FROM corruption_scope_history;

SELECT * FROM finish();
