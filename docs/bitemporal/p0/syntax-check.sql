\pset footer off
\set ON_ERROR_STOP on
-- prueft nur die Grammatik: raw_parser ueber den plpgsql-Validator
CREATE TEMP TABLE c(id serial, soll bool, q text);
CREATE FUNCTION pg_temp.ok(q text) RETURNS text LANGUAGE plpgsql AS $f$ BEGIN
 EXECUTE format('CREATE OR REPLACE FUNCTION pg_temp.x() RETURNS void LANGUAGE plpgsql AS %L','BEGIN '||q||'; END'); RETURN 'ok';
EXCEPTION WHEN syntax_error THEN RETURN SQLERRM; END $f$;
INSERT INTO c(soll,q) VALUES
-- neue Klauseln
(true,'SELECT * FROM t FOR SYSTEM_TIME AS OF now()'),
(true,'SELECT * FROM t FOR SYSTEM_TIME AS OF ''2026-01-01'' x WHERE x.a=1'),
(true,'SELECT * FROM t FOR SYSTEM_TIME AS OF $1 FOR valid_time AS OF $2 AS x (a,b) JOIN u FOR SYSTEM_TIME ALL AS y ON x.a=y.a'),
(true,'SELECT * FROM t FOR valid_time AS OF d1 FOR SYSTEM_TIME FROM a TO b'),
(true,'SELECT * FROM t FOR SYSTEM_TIME BETWEEN SYMMETRIC a AND b x, u'),
(true,'SELECT * FROM t FOR SYSTEM_TIME CONTAINED IN (a, b) x'),
(true,'SELECT * FROM t FOR PORTION OF valid_time FROM a TO b x'),
(true,'SELECT * FROM t FOR SYSTEM_TIME AS OF now() x FOR UPDATE'),
(true,'SELECT * FROM t FOR SYSTEM_TIME AS OF now() FOR NO KEY UPDATE OF t SKIP LOCKED'),
(true,'SELECT * FROM t FOR SYSTEM_TIME AS OF now() - interval ''1'' day x'),
(true,'SELECT * FROM t FOR valid_time FROM d - interval ''1'' year TO d x'),
(true,'SELECT * FROM t FOR "key" AS OF now()'),
(true,'SELECT * FROM t FOR SYSTEM_TIME AS OF now() TABLESAMPLE system (1)'),
(false,'SELECT * FROM t FOR key AS OF now()'),
(false,'SELECT * FROM t FOR SYSTEM_TIME AS OF now() history'),
(true,'SELECT * FROM t FOR SYSTEM_TIME AS OF now() AS history'),
(true,'UPDATE t FOR PORTION OF valid_time FROM a TO b SET x=1 WHERE id=1'),
(true,'UPDATE t FOR PORTION OF valid_time FROM a TO b AS s SET x=1'),
(true,'UPDATE t FOR PORTION OF valid_time FROM a UNTIL CHANGED s SET x=1 FROM u RETURNING *'),
(true,'UPDATE t FOR PORTION OF valid_time FROM $1 TO $2 SET x=1'),
(true,'DELETE FROM t FOR PORTION OF valid_time FROM a TO b USING u WHERE x=1'),
(true,'DELETE FROM t FOR PORTION OF valid_time FROM a UNTIL CHANGED WHERE x=1'),
(true,'INSERT INTO t VALUES (1) ON OVERLAP REPLACE'),
(true,'INSERT INTO t SELECT * FROM a JOIN b ON a.i=b.i ON OVERLAP FILL RETURNING *'),
(true,'INSERT INTO t SELECT * FROM a WHERE x ON OVERLAP ERROR'),
(true,'SELECT * FROM c LEFT JOIN r ON r.i=c.i OVERLAPPING PERIOD (c.vt, r.vt) AS vt'),
(true,'SELECT * FROM c JOIN r USING (i) OVERLAPPING PERIOD (c.vt, r.vt) JOIN z ON true'),
(true,'SELECT i, vt, sum(x) FROM c GROUP BY i, PERIOD valid_time AS vt HAVING true'),
(true,'SELECT vt, sum(x) FROM c GROUP BY PERIOD c.valid_time AS vt ORDER BY 1'),
(true,'CREATE TABLE t(a int, n text WITHOUT SYSTEM VERSIONING, s timestamptz GENERATED ALWAYS AS ROW START INVISIBLE, e timestamptz GENERATED ALWAYS AS ROW END, PERIOD FOR valid_time (a,b), PERIOD FOR SYSTEM_TIME (s,e), PRIMARY KEY (a, valid_time WITHOUT OVERLAPS WITHOUT GAPS)) WITH SYSTEM VERSIONING'),
(true,'CREATE TABLE t(a int) WITH SYSTEM VERSIONING (HISTORY TABLE h, HISTORY TABLESPACE x, HISTORY PARTITION BY SYSTEM_TIME INTERVAL ''1 year'', HISTORY RETENTION MINIMUM ''8 years'' ALIGN YEAR MAXIMUM ''10 years'', TIME CONFLICT ADJUST)'),
(true,'CREATE TABLE t(a int) WITH SYSTEM VERSIONING HISTORY TABLE h PARTITION BY SYSTEM_TIME INTERVAL ''1 year'''),
(true,'ALTER TABLE t ADD PERIOD FOR valid_time (a,b)'),(true,'ALTER TABLE t DROP PERIOD FOR valid_time'),
(true,'ALTER TABLE t ADD SYSTEM VERSIONING'),(true,'ALTER TABLE t ADD SYSTEM VERSIONING (HISTORY TABLE h)'),
(true,'ALTER TABLE t DROP SYSTEM VERSIONING KEEP HISTORY'),(true,'ALTER TABLE t SET SYSTEM VERSIONING SUSPEND'),
(true,'ALTER TABLE t DROP COLUMN c DROP HISTORY, DROP COLUMN d'),(true,'ALTER TABLE t ALTER COLUMN c SET INVISIBLE'),
(true,'DELETE HISTORY FROM t WHERE a=1 REASON ''x'' RETURNING *'),
(true,'DELETE HISTORY FROM t FOR SYSTEM_TIME BEFORE now()'),(true,'DELETE HISTORY FROM t BEFORE SYSTEM_TIME now()'),
(true,'DELETE HISTORY FROM t x USING u WHERE x.a=u.a REASON ''r'''),(true,'DELETE HISTORY FROM t REASON ''r'''),
(false,'DELETE HISTORY FROM t USING u REASON ''r'''),
(true,'EXPLAIN DELETE HISTORY FROM t'),(true,'REDACT HISTORY t (a,b) WHERE id=1 REASON ''r'''),(true,'ERASE FROM t WHERE id=1'),
(true,'GRANT SELECT HISTORY (a), DELETE HISTORY, SYSTEM VERSIONING ON t TO r'),(true,'CREATE POLICY p ON t FOR HISTORY USING (true)'),
-- Bestand, muss unveraendert gueltig bleiben
(true,'PERFORM 1 FROM t FOR UPDATE'),(true,'SELECT 1 FROM t FOR NO KEY UPDATE'),(true,'SELECT 1 FROM t x FOR SHARE OF x NOWAIT'),(true,'SELECT 1 FROM t FOR KEY SHARE'),
(true,'SELECT 1 FROM t FOR READ ONLY'),(true,'SELECT 1 FROM t FOR UPDATE FOR SHARE'),(true,'CREATE VIEW v AS TABLE t'),
(true,'SELECT substring(x FROM 1 FOR key) FROM t'),(true,'SELECT substring(x FOR share FROM no) FROM t'),(true,'SELECT substring(x FOR read) FROM t'),(true,'SELECT overlay(x PLACING y FROM 1 FOR key) FROM t'),
(true,'INSERT INTO t VALUES (1) ON CONFLICT (a) DO SELECT FOR UPDATE'),(true,'INSERT INTO t SELECT * FROM a JOIN b ON x ON CONFLICT DO NOTHING'),(true,'SELECT * FROM a JOIN overlap ON overlap.x=1'),(true,'SELECT * FROM a JOIN b ON overlap'),
(true,'CREATE VIEW v AS SELECT 1 FROM t WITH CHECK OPTION'),(true,'CREATE POLICY p ON t FOR UPDATE USING (true)'),
(true,'REVOKE GRANT OPTION FOR UPDATE ON t FROM r'),(true,'CREATE USER MAPPING FOR key SERVER s'),(true,'DROP USER MAPPING IF EXISTS FOR share SERVER s'),
(true,'SELECT t.for key FROM t'),(true,'SELECT 1 AS for'),
(true,'SELECT 1 history, 2 versioning, 3 reason, 4 portion, 5 overlapping, 6 erase, 7 redact, 8 gaps, 9 changed'),
(true,'SELECT * FROM history versioning, t reason, t portion'),(true,'CREATE TABLE history(system_time int, versioning int, erase int, portion reason)'),
(true,'CREATE TABLE t(period int, system text)'),(true,'CREATE TABLE t(period daterange)'),(true,'ALTER TABLE t ADD period int'),(true,'ALTER TABLE t DROP period'),(true,'ALTER TABLE t DROP system CASCADE'),
(true,'SELECT 1 FROM t GROUP BY period'),(true,'SELECT 1 FROM t GROUP BY period, x'),(true,'SELECT 1 FROM t GROUP BY period AT TIME ZONE ''UTC'''),(true,'SELECT 1 FROM t GROUP BY period(x)'),(true,'SELECT 1 FROM t GROUP BY period + 1'),
(true,'DELETE FROM history'),(true,'DELETE FROM t reason WHERE a=1'),(true,'UPDATE t SET history=1'),(true,'UPDATE t AS set SET a=1'),
(true,'CREATE TABLE t(system versioning)'),(true,'SELECT system versioning FROM t'),(true,'ALTER TABLE t ADD COLUMN system versioning'),
(true,'SELECT interval ''1'' year TO month'),(true,'SELECT reason ''x'''),(true,'ALTER TABLE t ADD system versioning');
SELECT count(*) FILTER (WHERE (r='ok')=soll) AS wie_erwartet, count(*) FILTER (WHERE (r='ok')<>soll) AS abweichend FROM (SELECT *,pg_temp.ok(q) r FROM c) z;
SELECT id,soll,r,q FROM (SELECT *,pg_temp.ok(q) r FROM c OFFSET 0) z WHERE (r='ok')<>soll;
