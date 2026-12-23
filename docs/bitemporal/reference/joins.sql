-- Referenzabfragen fuer temporale Joins, Aggregation, Coalescing und Luecken
-- Jede Abfrage wird Tag fuer Tag gegen eine einfache Auswertung geprueft. Erwartet: Abweichungen 0/0
-- Aufruf in einer leeren Datenbank: psql -X -f joins.sql mydb
\set ON_ERROR_STOP on
CREATE EXTENSION btree_gist;
SELECT setseed(0.42) \g /dev/null
-- zufaellige, je Schluessel ueberlappungsfreie Zeitraeume mit Luecken
CREATE FUNCTION mk(t text) RETURNS void LANGUAGE plpgsql AS $$ DECLARE d int; e int; k int; BEGIN
 EXECUTE format('CREATE TABLE %I(k int, v int, vt daterange, EXCLUDE USING gist(k WITH =, vt WITH &&))',t);
 FOR k IN 1..60 LOOP d:=0; WHILE d<120 LOOP d:=d+floor(random()*12)::int; e:=d+1+floor(random()*15)::int;
  EXECUTE format('INSERT INTO %I VALUES($1,$2,daterange(date ''2026-01-01''+$3,date ''2026-01-01''+$4))',t) USING k,floor(random()*3)::int,d,e; d:=e; END LOOP; END LOOP; END $$;
SELECT mk('a'), mk('b') \g /dev/null
CREATE TABLE days AS SELECT date '2026-01-01'+g AS d FROM generate_series(0,160) g;
-- 1 inner
CREATE VIEW j_inner AS SELECT a.k,a.v av,b.v bv,a.vt*b.vt vt FROM a JOIN b ON a.k=b.k AND a.vt&&b.vt;
-- 2 left
CREATE VIEW j_left AS
SELECT a.k,a.v av,b.v bv,a.vt*b.vt vt FROM a JOIN b ON a.k=b.k AND a.vt&&b.vt
UNION ALL
SELECT a.k,a.v,NULL,g FROM a CROSS JOIN LATERAL (SELECT range_agg(b.vt) m FROM b WHERE b.k=a.k AND b.vt&&a.vt) x
 CROSS JOIN LATERAL unnest(datemultirange(a.vt)-coalesce(x.m,'{}')) g;
-- 3 anti
CREATE VIEW j_anti AS SELECT a.k,a.v av,g vt FROM a CROSS JOIN LATERAL (SELECT range_agg(b.vt) m FROM b WHERE b.k=a.k AND b.vt&&a.vt) x
 CROSS JOIN LATERAL unnest(datemultirange(a.vt)-coalesce(x.m,'{}')) g;
-- 4 aggregation: Summe v ueber beide Quellen je Zeitpunkt, ueber alle k
CREATE VIEW agg AS WITH s AS (SELECT vt,v FROM a WHERE k<=5), p AS (SELECT lower(vt) d FROM s UNION SELECT upper(vt) FROM s),
 i AS (SELECT daterange(d,lead(d) OVER (ORDER BY d)) vt FROM p)
SELECT i.vt,count(*) n,sum(s.v) sv FROM i JOIN s ON s.vt && i.vt WHERE upper(i.vt) IS NOT NULL GROUP BY i.vt;
-- 5 coalesce
CREATE VIEW coal AS SELECT k,v,unnest(range_agg(vt)) vt FROM a GROUP BY k,v;
-- 6 luecken
CREATE VIEW gaps AS SELECT k,unnest(datemultirange(daterange('2026-01-01','2026-05-01'))-range_agg(vt)) vt FROM a GROUP BY k;
-- Pruefung Tag fuer Tag
CREATE FUNCTION chk(n text,q1 text,q2 text) RETURNS text LANGUAGE plpgsql AS $$ DECLARE x int; y int; c int; BEGIN
 EXECUTE format('SELECT count(*) FROM ((%s) EXCEPT ALL (%s)) z',q1,q2) INTO x; EXECUTE format('SELECT count(*) FROM ((%s) EXCEPT ALL (%s)) z',q2,q1) INTO y; EXECUTE format('SELECT count(*) FROM (%s) z',q2) INTO c;
 RETURN format('%s: %s Tageswerte, Abweichungen %s/%s',n,c,x,y); END $$;
SELECT chk('inner','SELECT k,av,bv,d FROM j_inner JOIN days ON vt@>d','SELECT a.k,a.v,b.v,d FROM days JOIN a ON a.vt@>d JOIN b ON b.k=a.k AND b.vt@>d')
UNION ALL SELECT chk('left','SELECT k,av,bv,d FROM j_left JOIN days ON vt@>d','SELECT a.k,a.v,b.v,d FROM days JOIN a ON a.vt@>d LEFT JOIN b ON b.k=a.k AND b.vt@>d')
UNION ALL SELECT chk('anti','SELECT k,av,d FROM j_anti JOIN days ON vt@>d','SELECT a.k,a.v,d FROM days JOIN a ON a.vt@>d WHERE NOT EXISTS(SELECT 1 FROM b WHERE b.k=a.k AND b.vt@>d)')
UNION ALL SELECT chk('agg','SELECT n,sv,d FROM agg JOIN days ON vt@>d','SELECT count(*),sum(v),d FROM days JOIN a ON a.vt@>d AND k<=5 GROUP BY d')
UNION ALL SELECT chk('coalesce','SELECT k,v,d FROM coal JOIN days ON vt@>d','SELECT k,v,d FROM days JOIN a ON vt@>d')
UNION ALL SELECT chk('luecken','SELECT k,d FROM gaps JOIN days ON vt@>d','SELECT k,d FROM days CROSS JOIN generate_series(1,60) k WHERE d<''2026-05-01'' AND NOT EXISTS(SELECT 1 FROM a WHERE a.k=k.k AND vt@>d)');
SELECT (SELECT count(*) FROM a) a_zeilen,(SELECT count(*) FROM coal) nach_coalesce;
