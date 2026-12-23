\set VERBOSITY verbose
\pset footer off
CREATE EXTENSION btree_gist;
\echo == 1 Versteckte Range-Spalte als STORED, NOT NULL, WITHOUT OVERLAPS, FK PERIOD
CREATE TABLE cu(id int, valid_from date NOT NULL, valid_to date NOT NULL, CHECK (valid_from<valid_to),
  valid_time daterange GENERATED ALWAYS AS (daterange(valid_from,valid_to)) STORED NOT NULL,
  PRIMARY KEY(id, valid_time WITHOUT OVERLAPS));
CREATE TABLE co(id int, cid int, valid_from date NOT NULL, valid_to date NOT NULL, rate numeric,
  valid_time daterange GENERATED ALWAYS AS (daterange(valid_from,valid_to)) STORED NOT NULL,
  PRIMARY KEY(id, valid_time WITHOUT OVERLAPS),
  FOREIGN KEY(cid, PERIOD valid_time) REFERENCES cu(id, PERIOD valid_time));
INSERT INTO cu VALUES (1,'2026-01-01','2026-07-01'),(1,'2026-07-01','infinity');
INSERT INTO co VALUES (1,1,'2026-03-01','2027-01-01',100);
\echo -- erwartet: Fehler Ueberlappung, FK-Fehler Kind, FK-Fehler Eltern
INSERT INTO co VALUES (1,1,'2026-12-01','2027-02-01',100);
INSERT INTO co VALUES (2,1,'2025-12-01','2027-02-01',100);
UPDATE cu SET valid_to='2026-06-01' WHERE valid_from='2026-01-01';
\echo -- erwartet: leere/umgekehrte Periode
INSERT INTO cu VALUES (9,'2026-05-01','2026-05-01');
INSERT INTO cu VALUES (9,'2026-05-02','2026-05-01');
\echo == 1b UNIQUE, eigener GiST-Index, EXCLUDE
ALTER TABLE cu ADD UNIQUE (id, valid_time WITHOUT OVERLAPS);
CREATE INDEX cu_vt ON cu USING gist(valid_time);
ALTER TABLE cu ADD EXCLUDE USING gist (id WITH =, valid_time WITH &&);
SET enable_seqscan=off; EXPLAIN (COSTS OFF) SELECT * FROM cu WHERE valid_time @> date '2026-02-01'; RESET enable_seqscan;
\echo == 2 Virtuelle Spalte
CREATE TABLE v(id int, a date, b date, vt daterange GENERATED ALWAYS AS (daterange(a,b)) VIRTUAL);
CREATE INDEX ON v USING gist(vt);
ALTER TABLE v ADD PRIMARY KEY(id, vt WITHOUT OVERLAPS);
\echo == 3 Fremdschluessel-Aktionen
CREATE TABLE f1(cid int, a date, b date, vt daterange GENERATED ALWAYS AS (daterange(a,b)) STORED, FOREIGN KEY(cid,PERIOD vt) REFERENCES cu(id,PERIOD valid_time) ON DELETE CASCADE);
CREATE TABLE f1(cid int, a date, b date, vt daterange GENERATED ALWAYS AS (daterange(a,b)) STORED, FOREIGN KEY(cid,PERIOD vt) REFERENCES cu(id,PERIOD valid_time) ON DELETE SET NULL);
CREATE TABLE f1(cid int, a date, b date, vt daterange GENERATED ALWAYS AS (daterange(a,b)) STORED, FOREIGN KEY(cid,PERIOD vt) REFERENCES cu(id,PERIOD valid_time) ON UPDATE CASCADE);
CREATE TABLE f1(cid int, a date, b date, vt daterange, FOREIGN KEY(cid,PERIOD vt) REFERENCES cu(id,PERIOD valid_time) ON DELETE RESTRICT);
\echo == 3b nicht-temporaler FK mit generierter Spalte (Vorbild)
CREATE TABLE p0(id int primary key); CREATE TABLE p1(a int, g int GENERATED ALWAYS AS (a) STORED REFERENCES p0 ON UPDATE CASCADE);
CREATE TABLE p1(a int, g int GENERATED ALWAYS AS (a) STORED REFERENCES p0 ON DELETE SET NULL);
CREATE TABLE p1(a int, g int GENERATED ALWAYS AS (a) STORED REFERENCES p0 ON DELETE CASCADE);
\echo == 4 Schemaaenderung an den Grenzspalten
ALTER TABLE cu ALTER COLUMN valid_from TYPE timestamptz;
ALTER TABLE cu RENAME COLUMN valid_from TO von;
ALTER TABLE cu RENAME COLUMN von TO valid_from;
ALTER TABLE cu DROP COLUMN valid_to;
\echo == 5 BEFORE-Trigger sieht die Spalte
CREATE FUNCTION trg() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN RAISE NOTICE 'NEW.valid_time=%', NEW.valid_time; RETURN NEW; END$$;
CREATE TRIGGER t BEFORE INSERT ON cu FOR EACH ROW EXECUTE FUNCTION trg();
INSERT INTO cu VALUES (5,'2026-01-01','2026-02-01');
\echo == 6 Logische Replikation: Primaerschluessel enthaelt generierte Spalte
CREATE PUBLICATION pub FOR TABLE cu;
UPDATE cu SET valid_to='2026-03-01' WHERE id=5;
DELETE FROM cu WHERE id=5;
ALTER PUBLICATION pub SET (publish_generated_columns=stored);
UPDATE cu SET valid_to='2026-03-01' WHERE id=5;
DROP PUBLICATION pub;
\echo == 7 Partitionierung nach generierter Spalte
CREATE TABLE pt(id int,a date,b date, vt daterange GENERATED ALWAYS AS (daterange(a,b)) STORED) PARTITION BY RANGE(vt);
\echo == 8 Groesse, Infinity, Zeitzone
SELECT pg_column_size(daterange('2026-01-01','2027-01-01')) mem_date, pg_column_size(tstzrange(now(),'infinity')) mem_tstz;
CREATE TABLE sz AS SELECT daterange('2026-01-01','2027-01-01') d, tstzrange(now(),'infinity') t; SELECT pg_column_size(d) d, pg_column_size(t) t FROM sz;
SELECT datemultirange(daterange('2026-01-01',NULL)) - datemultirange(daterange('2026-05-01','infinity')) AS rest_null_ende;
CREATE TABLE tz(a timestamptz,b timestamptz,vt tstzrange GENERATED ALWAYS AS (tstzrange(a,b)) STORED);
\echo == 9 Grenzwerte: verkehrte Grenzen treffen die Range-Funktion vor dem CHECK
INSERT INTO co VALUES (3,1,'2026-06-02','2026-06-01',1);
\echo == 10 Spaltenrechte: darf man UPDATE auf Grenzen, wenn vt keine Rechte hat
CREATE ROLE r1; GRANT INSERT(id,valid_from,valid_to),UPDATE(valid_to),SELECT(id,valid_from) ON cu TO r1; SET ROLE r1;
INSERT INTO cu(id,valid_from,valid_to) VALUES (6,'2026-01-01','2026-02-01'); UPDATE cu SET valid_to='2026-04-01' WHERE id=6; RESET ROLE;
\echo == 11 Alle Nachbarn verschieben: sofort und DEFERRABLE
CREATE TABLE sh(id int, a date, b date, vt daterange GENERATED ALWAYS AS (daterange(a,b)) STORED NOT NULL, UNIQUE(id,vt WITHOUT OVERLAPS));
INSERT INTO sh VALUES(1,'2026-05-02','2026-05-08'),(1,'2026-05-08','2026-05-12');
UPDATE sh SET a=a+1,b=b+1;
ALTER TABLE sh DROP CONSTRAINT sh_id_vt_key, ADD UNIQUE(id,vt WITHOUT OVERLAPS) DEFERRABLE INITIALLY IMMEDIATE;
UPDATE sh SET a=a+1,b=b+1;
CREATE TABLE shc(id int, vt daterange, FOREIGN KEY(id,PERIOD vt) REFERENCES sh(id,PERIOD vt));
