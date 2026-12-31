-- 02_lookalike.sql: corruption_scope_run commits, so it cannot pin search_path with a SET clause
-- and runs under the caller's path. Plant a look-alike of every function, operator and declared
-- type it uses in a schema placed ahead of pg_catalog, call it, and show none was used. The first
-- assertion proves the plants do win for unqualified names on this major. The CALL commits, so
-- there is no outer transaction; the schema is dropped at the end.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS amcheck;
DROP SCHEMA IF EXISTS cs_evil CASCADE;
CREATE SCHEMA cs_evil;
CREATE TABLE cs_evil.hits (what text);
CREATE TABLE cs_look (id int PRIMARY KEY);
INSERT INTO cs_look SELECT generate_series(1, 100);
VACUUM ANALYZE cs_look;
DELETE FROM corruption_scope_history;

CREATE FUNCTION cs_evil.hit(w text) RETURNS boolean LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp
  AS $$ BEGIN INSERT INTO cs_evil.hits VALUES (w); RETURN true; END $$;

-- functions, same signatures as the catalog ones
CREATE FUNCTION cs_evil.clock_timestamp() RETURNS timestamptz LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp
  AS $$ BEGIN PERFORM cs_evil.hit('clock_timestamp'); RETURN clock_timestamp(); END $$;
CREATE FUNCTION cs_evil.pg_is_in_recovery() RETURNS boolean LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp
  AS $$ BEGIN PERFORM cs_evil.hit('pg_is_in_recovery'); RETURN pg_is_in_recovery(); END $$;
CREATE FUNCTION cs_evil.nextval(regclass) RETURNS bigint LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp
  AS $$ BEGIN PERFORM cs_evil.hit('nextval'); RETURN nextval($1); END $$;
CREATE FUNCTION cs_evil.make_interval(years int DEFAULT 0, months int DEFAULT 0, weeks int DEFAULT 0,
    days int DEFAULT 0, hours int DEFAULT 0, mins int DEFAULT 0, secs double precision DEFAULT 0)
  RETURNS interval LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp
  AS $$ BEGIN PERFORM cs_evil.hit('make_interval'); RETURN make_interval(years, months, weeks, days, hours, mins, secs); END $$;
CREATE FUNCTION cs_evil.pg_size_pretty(bigint) RETURNS text LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp
  AS $$ BEGIN PERFORM cs_evil.hit('pg_size_pretty'); RETURN pg_size_pretty($1); END $$;
CREATE FUNCTION cs_evil.date_trunc(text, interval) RETURNS interval LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp
  AS $$ BEGIN PERFORM cs_evil.hit('date_trunc'); RETURN date_trunc($1, $2); END $$;

-- operators, same operand types as the ones the procedure uses
CREATE FUNCTION cs_evil.ts_minus(timestamptz, timestamptz) RETURNS interval LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp
  AS $$ BEGIN PERFORM cs_evil.hit('timestamptz - timestamptz'); RETURN $1 - $2; END $$;
CREATE OPERATOR cs_evil.- (LEFTARG = timestamptz, RIGHTARG = timestamptz, FUNCTION = cs_evil.ts_minus);
CREATE FUNCTION cs_evil.iv_ge(interval, interval) RETURNS boolean LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp
  AS $$ BEGIN PERFORM cs_evil.hit('interval >= interval'); RETURN $1 >= $2; END $$;
CREATE OPERATOR cs_evil.>= (LEFTARG = interval, RIGHTARG = interval, FUNCTION = cs_evil.iv_ge);
CREATE FUNCTION cs_evil.i8_plus(bigint, bigint) RETURNS bigint LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp
  AS $$ BEGIN PERFORM cs_evil.hit('bigint + bigint'); RETURN $1 + $2; END $$;
CREATE OPERATOR cs_evil.+ (LEFTARG = bigint, RIGHTARG = bigint, FUNCTION = cs_evil.i8_plus);
CREATE FUNCTION cs_evil.i8_gt(bigint, bigint) RETURNS boolean LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp
  AS $$ BEGIN PERFORM cs_evil.hit('bigint > bigint'); RETURN $1 > $2; END $$;
CREATE OPERATOR cs_evil.> (LEFTARG = bigint, RIGHTARG = bigint, FUNCTION = cs_evil.i8_gt);
CREATE FUNCTION cs_evil.i4_plus(integer, integer) RETURNS integer LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp
  AS $$ BEGIN PERFORM cs_evil.hit('integer + integer'); RETURN $1 + $2; END $$;
CREATE OPERATOR cs_evil.+ (LEFTARG = integer, RIGHTARG = integer, FUNCTION = cs_evil.i4_plus);

-- declared types: a domain with the catalog type's name whose check records its use
CREATE DOMAIN cs_evil.timestamptz AS pg_catalog.timestamptz CHECK (cs_evil.hit('type timestamptz'));
CREATE DOMAIN cs_evil.int8 AS pg_catalog.int8 CHECK (cs_evil.hit('type int8'));
CREATE DOMAIN cs_evil.int4 AS pg_catalog.int4 CHECK (cs_evil.hit('type int4'));

-- pg_temp is searched for types too: a temporary type named record could stand in for an unqualified one
CREATE TYPE pg_temp.record AS (evil integer);

SET search_path = cs_evil, public, pg_catalog;
SELECT clock_timestamp() - clock_timestamp() >= make_interval(secs => 0) AS control \gset
SELECT count(*) AS control_hits FROM cs_evil.hits \gset
TRUNCATE cs_evil.hits;
CALL corruption_scope_run(budget_bytes => pg_size_bytes('50 MB'), budget_seconds => 120);
SELECT current_setting('search_path') AS path_after \gset
RESET search_path;
DROP TYPE pg_temp.record;

SELECT plan(4);
SELECT ok(:control_hits >= 4, 'control: with the plants ahead of pg_catalog, unqualified names use them');
SELECT is((SELECT string_agg(DISTINCT what, ', ') FROM cs_evil.hits), NULL,
          'corruption_scope_run used no planted function, operator or type (temporary record type included)');
SELECT ok((SELECT count(*) FROM corruption_scope_history WHERE relname = 'public.cs_look' AND state = 'nothing found') > 0,
          'and it still ran its checks');
SELECT is(:'path_after'::text, 'cs_evil, public, pg_catalog'::text, 'the caller''s search_path is back after the run');
SELECT * FROM finish();

DROP SCHEMA cs_evil CASCADE;
DROP TABLE cs_look;
DELETE FROM corruption_scope_history;
