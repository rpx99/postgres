-- Referenzmodell zur Spezifikation "Native Bitemporalitaet fuer PostgreSQL 19"
-- Zweck: Orakel fuer die Tests. Trigger-Prototyp, KEINE Implementierungsvorlage.
-- Geprueft auf PostgreSQL 16 mit einer Sitzung. Aufruf in einer leeren Datenbank:
--   psql -X -f model.sql mydb
-- fpo()  = UPDATE/DELETE ... FOR PORTION OF     ins()  = INSERT ... ON OVERLAP
-- asof() = FOR SYSTEM_TIME AS OF                fuzz() = Zufallstest gegen ein Tagesmodell
\set ON_ERROR_STOP on
CREATE EXTENSION btree_gist;
SET timezone='Europe/Berlin';
CREATE TABLE contracts(
  id int, rate numeric, valid daterange NOT NULL CHECK (NOT isempty(valid)),
  sys_start timestamptz NOT NULL DEFAULT now(),
  EXCLUDE USING gist (id WITH =, valid WITH &&) DEFERRABLE INITIALLY DEFERRED);
CREATE TABLE contracts_hist(id int, rate numeric, valid daterange, sys_start timestamptz, sys_end timestamptz, CHECK(sys_start<sys_end));
-- Systemzeit: Uhr steuerbar fuer Tests (setzt der Core sonst aus der Transaktion)
CREATE FUNCTION ts() RETURNS timestamptz LANGUAGE sql STABLE AS $$ SELECT coalesce(nullif(current_setting('t.now',true),'')::timestamptz, transaction_timestamp()) $$;
CREATE FUNCTION sv() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP='INSERT' THEN NEW.sys_start:=ts(); RETURN NEW; END IF;
  IF OLD.sys_start > ts() THEN
    RAISE EXCEPTION 'system time conflict: row since %, transaction at %', OLD.sys_start, ts() USING ERRCODE='40001'; END IF;
  IF OLD.sys_start < ts() THEN
    INSERT INTO contracts_hist VALUES(OLD.id,OLD.rate,OLD.valid,OLD.sys_start,ts()); END IF;
  IF TG_OP='DELETE' THEN RETURN OLD; END IF;
  NEW.sys_start:=ts(); RETURN NEW;
END $$;
CREATE TRIGGER sv BEFORE INSERT OR UPDATE OR DELETE ON contracts FOR EACH ROW EXECUTE FUNCTION sv();
-- FOR PORTION OF
CREATE FUNCTION fpo(p_id int, p daterange, p_rate numeric, p_del bool DEFAULT false) RETURNS int LANGUAGE plpgsql AS $$
DECLARE r record; n int:=0; l daterange;
BEGIN
  FOR r IN SELECT ctid c,* FROM contracts WHERE id=p_id AND valid&&p ORDER BY valid FOR UPDATE LOOP
    n:=n+1;
    IF p_del THEN DELETE FROM contracts WHERE ctid=r.c;
    ELSE UPDATE contracts SET rate=p_rate, valid=r.valid*p WHERE ctid=r.c; END IF;
    FOR l IN SELECT unnest(datemultirange(r.valid)-datemultirange(p)) LOOP
      INSERT INTO contracts VALUES(r.id,r.rate,l); END LOOP;
  END LOOP; RETURN n;
END $$;
CREATE FUNCTION asof(t timestamptz) RETURNS TABLE(id int, rate numeric, valid daterange, sys_start timestamptz, sys_end timestamptz) LANGUAGE sql STABLE AS $$
 SELECT id,rate,valid,sys_start,'infinity' FROM contracts WHERE sys_start<=t
 UNION ALL SELECT * FROM contracts_hist WHERE sys_start<=t AND sys_end>t $$;
\set ON_ERROR_STOP on
\pset footer off
-- INSERT mit Einpassung: error | replace | fill
CREATE FUNCTION ins(p_id int,p daterange,p_rate numeric,mode text) RETURNS int LANGUAGE plpgsql AS $$ DECLARE n int; BEGIN
 IF mode='replace' THEN PERFORM fpo(p_id,p,NULL,true); INSERT INTO contracts VALUES(p_id,p_rate,p); RETURN 1;
 ELSIF mode='fill' THEN INSERT INTO contracts SELECT p_id,p_rate,g FROM unnest(datemultirange(p)-coalesce((SELECT range_agg(valid) FROM contracts WHERE id=p_id AND valid&&p),'{}')) g; GET DIAGNOSTICS n=ROW_COUNT; RETURN n;
 ELSE IF EXISTS(SELECT 1 FROM contracts WHERE id=p_id AND valid&&p) THEN RAISE EXCLUSION_VIOLATION; END IF; INSERT INTO contracts VALUES(p_id,p_rate,p); RETURN 1; END IF; END $$;
\echo == 13 Lagen: Zeile Z gegen Portion P=[10,20) Mai
SELECT set_config('t.now','2026-01-01',false) \g /dev/null
CREATE TABLE lage(n int,name text,a int,b int); INSERT INTO lage VALUES
(1,'davor',2,5),(2,'grenzt davor an',5,10),(3,'ragt vorn heraus',5,15),(4,'ragt vorn heraus, gleiches Ende',5,20),(5,'umschliesst',5,25),(6,'gleicher Beginn, ragt hinten heraus',10,25),(7,'gleich',10,20),
(8,'innen, gleicher Beginn',10,15),(9,'innen',12,18),(10,'innen, gleiches Ende',15,20),(11,'ragt hinten heraus',15,25),(12,'grenzt danach an',20,25),(13,'danach',22,25);
CREATE FUNCTION mai(a int,b int) RETURNS daterange LANGUAGE sql AS $$ SELECT daterange(date '2026-05-01'+a-1,date '2026-05-01'+b-1) $$;
CREATE FUNCTION show(p_id int) RETURNS text LANGUAGE sql AS $$ SELECT string_agg(format('%s:%s-%s',coalesce(rate::text,'?'),extract(day FROM lower(valid)),extract(day FROM upper(valid))),' ' ORDER BY valid) FROM contracts WHERE id=p_id $$;
CREATE TABLE res(n int,op text,r text);
DO $$ DECLARE l record; o text; BEGIN FOR l IN SELECT * FROM lage LOOP FOREACH o IN ARRAY ARRAY['update','delete','ins replace','ins fill','ins error'] LOOP
 DELETE FROM contracts; INSERT INTO contracts VALUES(1,1,mai(l.a,l.b));
 BEGIN IF o='update' THEN PERFORM fpo(1,mai(10,20),2); ELSIF o='delete' THEN PERFORM fpo(1,mai(10,20),NULL,true); ELSE PERFORM ins(1,mai(10,20),2,substr(o,5)); END IF;
 INSERT INTO res VALUES(l.n,o,coalesce(show(1),'-')); EXCEPTION WHEN exclusion_violation THEN INSERT INTO res VALUES(l.n,o,'Fehler'); END; END LOOP; END LOOP; DELETE FROM contracts; DELETE FROM contracts_hist; END $$;
SELECT l.n,l.name,l.a||'-'||l.b z,max(r) FILTER (WHERE op='update') upd,max(r) FILTER (WHERE op='delete') del,max(r) FILTER (WHERE op='ins replace') ins_replace,max(r) FILTER (WHERE op='ins fill') ins_fill,max(r) FILTER (WHERE op='ins error') ins FROM lage l JOIN res USING(n) GROUP BY 1,2,3 ORDER BY 1;
\echo == mehrere Zeilen plus Luecke: 1:2-8 2:8-12 [Luecke] 3:15-25, Portion 5-18
CREATE FUNCTION reset() RETURNS void LANGUAGE sql AS $$ DELETE FROM contracts; INSERT INTO contracts VALUES(1,1,mai(2,8)),(1,2,mai(8,12)),(1,3,mai(15,25)) $$;
SELECT reset(); SELECT fpo(1,mai(5,18),9),show(1); SELECT show(1) upd; SELECT reset(); SELECT fpo(1,mai(5,18),NULL,true); SELECT show(1) del; SELECT reset(); SELECT ins(1,mai(5,18),9,'replace'); SELECT show(1) repl; SELECT reset(); SELECT ins(1,mai(5,18),9,'fill'); SELECT show(1) fill;
\echo == Zeitraeume aller Nachbarn um 1 Tag verschieben: sofortige gegen aufgeschobene Pruefung
CREATE TABLE sh(id int,valid daterange,EXCLUDE USING gist(id WITH =,valid WITH &&)); INSERT INTO sh VALUES(1,mai(2,8)),(1,mai(8,12)),(1,mai(12,20));
-- Der folgende Fehler (23P01) ist erwartet
\set ON_ERROR_STOP off
UPDATE sh SET valid=daterange(lower(valid)+1,upper(valid)+1);
\set ON_ERROR_STOP on
SELECT reset(); UPDATE contracts SET valid=daterange(lower(valid)+1,upper(valid)+1); SELECT show(1) aufgeschoben_ok;
\echo == Schluesselwechsel in eine Ueberlappung
SELECT reset(); INSERT INTO contracts VALUES(2,7,mai(1,30));
-- Der folgende Fehler (23P01) ist erwartet
\set ON_ERROR_STOP off
UPDATE contracts SET id=2 WHERE id=1 AND rate=3;
\set ON_ERROR_STOP on
DELETE FROM contracts; DELETE FROM contracts_hist;
\echo == Zufallstest gegen Tagesmodell in beiden Zeiten
CREATE TABLE m(id int,d date,rate numeric,PRIMARY KEY(id,d)); CREATE TABLE snap(step int,id int,d date,rate numeric);
CREATE FUNCTION fuzz(steps int,seed float) RETURNS text LANGUAGE plpgsql AS $$
DECLARE i int; k int; a int; b int; o int; p daterange; v numeric; bad int:=0; ovl int:=0; e record; c int[]:=array_fill(0,ARRAY[8]); u date; BAS date:='2026-01-01'; BEGIN
 PERFORM setseed(seed); TRUNCATE m,snap,contracts,contracts_hist;
 FOR i IN 1..steps LOOP
  PERFORM set_config('t.now',(timestamptz '2026-01-01'+i*interval '1 minute')::text,false);
  k:=1+floor(random()*3); a:=floor(random()*60); b:=a+1+floor(random()*25); p:=daterange(BAS+a,BAS+b); v:=floor(random()*4); o:=1+floor(random()*8); c[o]:=c[o]+1;
  IF o=1 THEN PERFORM fpo(k,p,v); UPDATE m SET rate=v WHERE id=k AND d<@p;
  ELSIF o=2 THEN PERFORM fpo(k,p,NULL,true); DELETE FROM m WHERE id=k AND d<@p;
  ELSIF o=3 THEN PERFORM ins(k,p,v,'replace'); DELETE FROM m WHERE id=k AND d<@p; INSERT INTO m SELECT k,BAS+g,v FROM generate_series(a,b-1) g;
  ELSIF o=4 THEN PERFORM ins(k,p,v,'fill'); INSERT INTO m SELECT k,BAS+g,v FROM generate_series(a,b-1) g ON CONFLICT DO NOTHING;
  ELSIF o=5 THEN BEGIN PERFORM ins(k,p,v,'error'); INSERT INTO m SELECT k,BAS+g,v FROM generate_series(a,b-1) g; EXCEPTION WHEN exclusion_violation THEN IF NOT EXISTS(SELECT 1 FROM m WHERE id=k AND d<@p) THEN bad:=bad+1; END IF; END;
  ELSIF o=6 THEN SELECT upper(valid) INTO u FROM contracts WHERE id=k AND valid@>(BAS+a); IF u IS NOT NULL THEN PERFORM fpo(k,daterange(BAS+a,u),v); UPDATE m SET rate=v WHERE id=k AND d>=BAS+a AND d<u; END IF;
  ELSIF o=7 THEN IF random()<0.3 THEN DELETE FROM contracts WHERE id=k AND valid@>(BAS+a); DELETE FROM m WHERE id=k AND d<@coalesce((SELECT valid FROM contracts_hist WHERE id=k AND valid@>(BAS+a) AND sys_end=ts()),'empty'::daterange); END IF;
  ELSE PERFORM fpo(k,p,v); PERFORM fpo(k,daterange(BAS+a,BAS+a+3),v+10); UPDATE m SET rate=v WHERE id=k AND d<@p; UPDATE m SET rate=v+10 WHERE id=k AND d>=BAS+a AND d<BAS+a+3;
  END IF;
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
  INSERT INTO snap SELECT i,* FROM m;
  IF EXISTS((SELECT id,d,rate FROM m EXCEPT SELECT id,g::date,rate FROM contracts,generate_series(lower(valid),upper(valid)-1,interval '1 day') g) UNION ALL (SELECT id,g::date,rate FROM contracts,generate_series(lower(valid),upper(valid)-1,interval '1 day') g EXCEPT SELECT id,d,rate FROM m)) THEN bad:=bad+1; END IF;
 END LOOP;
 -- jeder alte Wissensstand gegen seine Kopie
 SELECT count(*) INTO a FROM (
  (SELECT * FROM snap EXCEPT SELECT s,x.id,g::date,x.rate FROM generate_series(1,steps) s CROSS JOIN LATERAL asof(timestamptz '2026-01-01'+s*interval '1 minute') x, generate_series(lower(x.valid),upper(x.valid)-1,interval '1 day') g)
  UNION ALL (SELECT s,x.id,g::date,x.rate FROM generate_series(1,steps) s CROSS JOIN LATERAL asof(timestamptz '2026-01-01'+s*interval '1 minute') x, generate_series(lower(x.valid),upper(x.valid)-1,interval '1 day') g EXCEPT SELECT * FROM snap)) z;
 SELECT count(*) INTO b FROM (SELECT id,valid,tstzrange(sys_start,sys_end) s,row_number() OVER () n FROM (SELECT id,valid,sys_start,'infinity'::timestamptz sys_end FROM contracts UNION ALL SELECT id,valid,sys_start,sys_end FROM contracts_hist) q) x JOIN (SELECT id,valid,tstzrange(sys_start,sys_end) s,row_number() OVER () n FROM (SELECT id,valid,sys_start,'infinity'::timestamptz sys_end FROM contracts UNION ALL SELECT id,valid,sys_start,sys_end FROM contracts_hist) q) y ON x.id=y.id AND x.valid&&y.valid AND x.s&&y.s AND x.n<y.n;
 RETURN format('Schritte %s, Operationen %s, Tageswerte %s, Fehler aktuell %s, Fehler Zeitreise %s, ueberlappende Rechtecke %s, History-Zeilen %s',steps,c,(SELECT count(*) FROM snap),bad,a,b,(SELECT count(*) FROM contracts_hist)); END $$;
SELECT fuzz(400,s) FROM unnest(ARRAY[0.11,0.22,0.33,0.44,0.55]) s;
