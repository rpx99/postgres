# Prüfauftrag, Runde 3: Bitemporale Erweiterung für PostgreSQL 19

Du prüfst fremden Code. Du suchst Fehler und meldest sie. Du änderst nichts.

In Runde 2 hast du den Stand `af662a68` geprüft und vier Befunde gemeldet, R2-1 bis R2-4. Alle vier haben sich bestätigt. Drei sind behoben, R2-2 ist dokumentiert. Die Korrekturen stammen von einem KI-Modell und wurden noch von niemand anderem geprüft.

Diese Runde ist klein. Prüfe nur die drei neuen Commits:

| Commit | Inhalt | Befunde |
| --- | --- | --- |
| `ec80f53d` | Lücken in der History nach dem Anpassen der Systemzeit, Constraints nur einmal auswerten | R2-1, R2-3 |
| `f46b22f4` | `REPLICA IDENTITY` der History nach `DETACH PARTITION` | R2-4 |
| `8bf01261` | Dokumentation zur Verklemmung bei `pg_maintain_history()` | R2-2 |

Der Schwerpunkt ist `ec80f53d`. Die Lücken bei `TIME CONFLICT ADJUST` waren nach der ersten Korrektur nicht ganz weg. Finde heraus, ob sie es jetzt sind.

## Regeln für dich

1. **Nur Befunde.** Ändere keine vorhandene Datei, committe nichts, öffne keinen Pull Request und kein Issue. Schreiben darfst du nur in den Ordner `befunde/runde-3/` im Checkout, in den Installationsordner `$HOME/pg-review3`, falls nötig `$HOME/pg-review2`, und nach `/tmp`. Dateien, die beim Bauen und Testen entstehen, sind erlaubt.
2. **Ein einziger Bericht.** Er heißt `befunde/runde-3/bericht.md`. Schreibe keine Teilberichte. Gib ihn am Ende auch als Antwort aus.
3. **Ohne Rückfragen.** Bearbeite alles in einem Durchgang.
4. **Belege statt Vermutungen.** Jeder Befund nennt Datei und Zeile und den Weg, auf dem der Fehler eintritt. Führe wenn möglich einen Testfall aus und schreibe, ob du ihn ausgeführt oder den Code nur gelesen hast.
5. **Vergleiche mit dem alten Stand `af662a68`.** Ein Test, der auf dem neuen Stand besteht, beweist erst dann etwas, wenn er auf dem alten scheitert.
6. **Findest du keinen Fehler, schreibe das.** Nenne, was du geprüft hast. Erfinde nichts. Stil und Benennung interessieren nicht.
7. **Beende nur Server und Prozesse, die du selbst gestartet hast**, immer über deren Datenverzeichnis oder Prozessnummer.
8. Berichte früherer Runden in `befunde/` darfst du lesen und nutzen, aber nicht ändern.

## Der Stand

Geprüft wird `ec80f53d`, der Endstand von `bitemporal/review-fixes`. Dieser Branch enthält genau diesen Code und dazu nur die Aufträge. Kontrolliere das zuerst:

```bash
git merge-base --is-ancestor ec80f53d HEAD && git diff --stat ec80f53d HEAD
```

Erwartet: genau `GEMINI.md`, `GEMINI-RUNDE-1.md` und `GEMINI-RUNDE-2.md`. Kommt ein Fehler oder mehr, führe `git pull --ff-only` aus. Hilft das nicht, brich ab und melde es.

Alle Änderungen seit Runde 2 zeigt `git diff af662a68 ec80f53d`. Begriffe und Regeln stehen in `GEMINI-RUNDE-1.md`, entschiedene Fragen und ältere bekannte Lücken in `GEMINI-RUNDE-2.md`.

## Bekannt: kein Befund

- **R2-2:** Ruft jemand `pg_maintain_history()` in einer Transaktion auf, die die Tabelle vorher schon benutzt hat, kann es weiter eine Verklemmung geben (40P01). Die Funktion kann eine Sperre nicht freigeben, die die Transaktion schon hatte. Das steht jetzt in der Dokumentation.
- **`DELETE` und danach `INSERT` als zwei Befehle** in einer Transaktion: Wird die Systemzeit dazwischen angepasst, zeigt die History für die Zeit dazwischen keine Zeile. Die Zeile war in dieser Reihenfolge wirklich gelöscht.
- **Eigene Zeilen behalten ihre Zeit:** Ändert eine Transaktion eine Zeile zweimal und wird die Systemzeit dazwischen angepasst, behält die Zeile bei einem gewöhnlichen `UPDATE` die frühere Systemzeit. Es entsteht keine weitere Version.
- **Constraints doppelt:** Stellt ein `BEFORE DELETE`-Trigger während `ON OVERLAP REPLACE` die Systemzeit weiter, werden `CHECK` und `WITH CHECK OPTION` weiterhin zweimal ausgewertet.
- **Laufzeit:** `UPDATE` mit `BEFORE ROW`-Trigger ist etwa 7 bis 14 % langsamer als vor Runde 1.
- **Fremdschlüssel:** Nach zehn Wiederholungen ist ein falscher Fehler `23503` theoretisch möglich.
- **Erste Synchronisation:** Sie kann nach einem Absturz des Abonnenten hängen, weil der Slot vor dem Commit gelöscht wird. Dieser Code ist unverändertes PostgreSQL.

## Bauen

PostgreSQL läuft nicht als `root`. Nötig sind ein C-Compiler, `make`, `bison`, `flex`, `perl` und das Perl-Modul `IPC::Run`. In einem vorhandenen Checkout ist `make clean` Pflicht, weil sich Header geändert haben.

```bash
export NEU="$HOME/pg-review3" ALT="$HOME/pg-review2"
./configure --prefix="$NEU" --enable-cassert --enable-debug \
    --enable-tap-tests --enable-injection-points --without-icu --without-readline
make -s clean
make -s -j"$(nproc)" world-bin
make -s install-world-bin
mkdir -p befunde/runde-3
```

Der alte Stand `af662a68` liegt aus Runde 2 meist noch in `$HOME/pg-review2`. Fehlt er, baue ihn:

```bash
if [ ! -x "$ALT/bin/postgres" ]; then
  git worktree add --detach /tmp/pg-alt2 af662a68
  (cd /tmp/pg-alt2 && ./configure --prefix="$ALT" --enable-cassert --enable-debug \
      --enable-injection-points --without-icu --without-readline \
    && make -s -j"$(nproc)" world-bin && make -s install-world-bin)
fi
```

Zwei Server mit neuen Datenverzeichnissen, der neue Stand auf Port 5555, der alte auf Port 5557:

```bash
"$NEU/bin/initdb" -A trust -D /tmp/review3-neu
"$NEU/bin/pg_ctl" -w -D /tmp/review3-neu -o "-p 5555 -k /tmp -c listen_addresses=" -l /tmp/review3-neu.log start
"$ALT/bin/initdb" -A trust -D /tmp/review3-alt
"$ALT/bin/pg_ctl" -w -D /tmp/review3-alt -o "-p 5557 -k /tmp -c listen_addresses=" -l /tmp/review3-alt.log start
```

Eigene Abläufe mit mehreren Sitzungen, einmal je Server:

```bash
for p in 5557 5555; do
  src/test/isolation/isolationtester "host=/tmp port=$p dbname=postgres" < befunde/runde-3/probe.spec
done
```

Gute Vorlagen sind die Fälle in `src/test/isolation/specs/system-versioning-overlap.spec`. Dort steht auch, wie man eine Lücke erkennt.

Vorhandene Tests, nacheinander ausführen. Sie bestehen, suche also Fälle, die ihnen fehlen:

```bash
make -C src/test/regress check
make -C src/test/isolation check
```

## Aufgabe 1: Lücken in der History (`ec80f53d`)

**So arbeitet der Code.** Trifft eine Transaktion mit `TIME CONFLICT ADJUST` auf eine spätere Änderung, bekommt sie eine spätere Systemzeit. Eine alte Zeile kann dann schon zur früheren Zeit T1 geendet haben, während ihr Ersatz erst zur späteren Zeit T2 beginnt. Für die Zeit von T1 bis T2 schreibt der Code jetzt eine zusätzliche Version in die History (`ExecVersioningFillGap()` in `execVersioning.c`, `ExecFillReplaceGaps()` in `nodeModifyTable.c`). Außerdem sucht `ExecPrepareReplace()` die überlappten Zeilen jetzt, bevor Constraints geprüft werden.

**Das muss gelten.** Solange kein Befehl etwas löscht oder kürzt, geht zu keinem Zeitpunkt der Systemzeit ein Teil des Gültigkeitszeitraums verloren. Zu keinem Zeitpunkt gibt es zwei Versionen für denselben Schlüssel und Zeitraum. Jede Version hat `sys_start < sys_end`.

Fragen, als Startpunkte und nicht als Grenzen:

1. Stelle R2-1 mit deinen beiden Abläufen aus Runde 2 auf beiden Ständen nach. Ist er behoben?
2. Entsteht auf anderem Weg noch eine Lücke oder Überlappung? Denke an:
   - `ON OVERLAP REPLACE` mit mehreren Quellzeilen, von denen mehrere nacheinander die Systemzeit anpassen
   - `UPDATE` und `UPDATE FOR PORTION OF`, die den Schlüssel ändern, auf Zeilen, die die eigene Transaktion schon geändert hat
   - Wechsel in eine andere Partition, auch bei anderer Spaltenreihenfolge, gelöschten Spalten und mehreren Ebenen
   - `MERGE`, `ON CONFLICT DO UPDATE`, `ON OVERLAP FILL` und datenändernde CTEs
   - mehrere `UNIQUE`-Schlüssel, auch ohne `WITHOUT OVERLAPS`
   - Savepoints mit Rollback zwischen den Befehlen
   - `REPEATABLE READ` und `SERIALIZABLE`
3. Hat die zusätzliche Version den richtigen Inhalt? Prüfe gespeicherte und virtuelle generierte Spalten, auch solche, die von `sys_start` abhängen, große Werte (TOAST), Domains, Multiranges und Spalten `WITHOUT SYSTEM VERSIONING`.
4. Stört die zusätzliche Version etwas anderes? Prüfe partitionierte History, `SYSTEM VERSIONING SUSPEND`, eigene Eindeutigkeitsprüfungen der History, temporale Fremdschlüssel, `pg_check_versioning()` und Dump mit Einspielen.
5. Trigger: Was geschieht, wenn ein `BEFORE`-Trigger die Zeile verwirft oder ändert, selbst in dieselbe Tabelle schreibt oder die Systemzeit weiterstellt?
6. Hat sich ohne `ADJUST` oder ohne Versionierung etwas an `INSERT ... ON OVERLAP` geändert, etwa Ergebnis, Reihenfolge der Fehler oder Laufzeit? Die Suche nach überlappten Zeilen läuft jetzt früher.
7. Werden `CHECK` und `WITH CHECK OPTION` wirklich nur einmal ausgewertet, und sehen sie die endgültige Zeile (R2-3)?

**Belastungstest.** Das Skript ändert mit mehreren Sitzungen gleichzeitig eine einfache und eine partitionierte Tabelle und eine mit Multiranges. Kein Befehl darin löscht oder kürzt etwas, also darf nie ein Zeitraum verloren gehen. Speichere es als `befunde/runde-3/last.sh`:

```bash
#!/bin/bash
# Ändert versionierte Tabellen mit mehreren Sitzungen und sucht danach in der
# History nach Lücken und Überlappungen.
# Aufruf: last.sh <Port> [Transaktionen je Sitzung]
export PGHOST=/tmp PGPORT=${1:?Port fehlt} PGDATABASE=postgres
export PGOPTIONS="-c client_min_messages=error -c deadlock_timeout=10ms"
N=${2:-300}; D=$(mktemp -d)
psql -Xq -v ON_ERROR_STOP=1 <<'EOF' || exit 1
DROP TABLE IF EXISTS last_t, last_p, last_m;
DROP SEQUENCE IF EXISTS last_s;
CREATE SEQUENCE last_s;
CREATE TABLE last_t (id int4range, f date, t date, x int,
  len int GENERATED ALWAYS AS (t - f) STORED,
  PERIOD FOR v (f, t), PRIMARY KEY (id, v WITHOUT OVERLAPS))
  WITH SYSTEM VERSIONING (TIME CONFLICT ADJUST);
CREATE TABLE last_p (id int4range, f date, t date, x int,
  len int GENERATED ALWAYS AS (t - f) STORED,
  PERIOD FOR v (f, t), PRIMARY KEY (id, v WITHOUT OVERLAPS)) PARTITION BY RANGE (id)
  WITH SYSTEM VERSIONING (TIME CONFLICT ADJUST);
CREATE TABLE last_p1 PARTITION OF last_p FOR VALUES FROM (MINVALUE) TO ('[3,3]');
-- die zweite Partition hat eine andere Spaltenreihenfolge
CREATE TABLE last_p2 (x int, t date, id int4range NOT NULL, f date,
  len int GENERATED ALWAYS AS (t - f) STORED,
  PERIOD FOR v (f, t), PRIMARY KEY (id, v WITHOUT OVERLAPS))
  WITH SYSTEM VERSIONING (TIME CONFLICT ADJUST);
ALTER TABLE last_p ATTACH PARTITION last_p2 FOR VALUES FROM ('[3,3]') TO (MAXVALUE);
CREATE TABLE last_m (id int4range, v int4multirange, x int,
  PRIMARY KEY (id, v WITHOUT OVERLAPS))
  WITH SYSTEM VERSIONING (TIME CONFLICT ADJUST);
EOF
for T in last_t last_p last_m; do
  # Zeitraum ab Tag $1 mit Länge $2, als Werte für die Spalten
  if [ $T = last_m ]; then
    C="id, v, x"; R=v; MR=int4multirange
    z() { echo "int4multirange(int4range($1, $1 + $2))"; }
  else
    C="id, f, t, x"; R="daterange(f, t)"; MR=datemultirange
    z() { echo "date '2020-01-01' + $1, date '2020-01-01' + $1 + $2"; }
  fi
  {
    for i in 1 2 3; do echo "\\set f$i random(0, 80)"; echo "\\set l$i random(1, 30)"; done
    echo "\\set a random(1, 4)"; echo "\\set b random(1, 4)"; echo "\\set us random(0, 1500)"
    echo "BEGIN;"
    echo "INSERT INTO $T ($C) VALUES (int4range(:a, :a, '[]'), $(z :f1 :l1), nextval('last_s')) ON OVERLAP REPLACE;"
    echo "\\sleep :us us"
    echo "INSERT INTO $T ($C) VALUES (int4range(:b, :b, '[]'), $(z :f2 :l2), nextval('last_s')), (int4range(:b, :b, '[]'), $(z ":f2 + :l2 + 3" :l3), nextval('last_s')), (int4range(:a + 4, :a + 4, '[]'), $(z :f1 :l3), nextval('last_s')) ON OVERLAP REPLACE;"
    [ $T = last_m ] || echo "UPDATE $T FOR PORTION OF v FROM date '2020-01-01' + :f3 TO date '2020-01-01' + :f3 + :l3 SET x = nextval('last_s') WHERE id = int4range(:a, :a, '[]');"
    echo "INSERT INTO $T ($C) VALUES (int4range(:a, :a, '[]'), $(z :f3 :l3), nextval('last_s')) ON OVERLAP REPLACE;"
    echo "COMMIT;"
  } > "$D/$T.sql"
  pgbench -n -c 6 -j 2 -t "$N" --max-tries=3 -f "$D/$T.sql" > "$D/$T.out" 2>&1 ||
    { cat "$D/$T.out"; exit 1; }
  # Zu jeder Grenze der Systemzeit muss der abgedeckte Zeitraum eines Schlüssels
  # mindestens der von vorher sein.
  psql -XAt <<EOF
WITH h AS MATERIALIZED (
  SELECT id, $R AS r, sys_start AS s, sys_end AS e FROM $T FOR SYSTEM_TIME ALL),
b AS (SELECT id, s AS zeit FROM h UNION SELECT id, e FROM h WHERE e < 'infinity'),
c AS (SELECT id, zeit,
        (SELECT range_agg(u) FROM h, unnest(h.r::$MR) u
          WHERE h.id = b.id AND s <= zeit AND e > zeit) AS da FROM b),
d AS (SELECT da, lag(da) OVER (PARTITION BY id ORDER BY zeit) AS vorher FROM c)
SELECT '$T: ' || count(*) || ' Zeitpunkte, '
       || count(*) FILTER (WHERE vorher IS NOT NULL AND NOT coalesce(da @> vorher, false)) || ' Lücken, '
       || (SELECT count(*) FROM h x JOIN h y ON x.id = y.id AND x.r && y.r AND x.s < y.e
             AND y.s < x.e AND (x.s, x.r) < (y.s, y.r)) || ' Überlappungen, '
       || (SELECT count(*) FROM pg_check_versioning('$T')) || ' Meldungen'
  FROM d;
EOF
done
rm -r "$D"
```

Aufruf für beide Stände:

```bash
PATH="$NEU/bin:$PATH" bash befunde/runde-3/last.sh 5555
PATH="$ALT/bin:$PATH" bash befunde/runde-3/last.sh 5557
```

Ergebnis auf dem Rechner des Entwicklers, neuer Stand und danach alter Stand:

```
last_t: 3119 Zeitpunkte, 0 Lücken, 0 Überlappungen, 0 Meldungen
last_p: 3218 Zeitpunkte, 0 Lücken, 0 Überlappungen, 0 Meldungen
last_m: 3225 Zeitpunkte, 0 Lücken, 0 Überlappungen, 0 Meldungen

last_t: 3163 Zeitpunkte, 24 Lücken, 0 Überlappungen, 0 Meldungen
last_p: 3157 Zeitpunkte, 30 Lücken, 0 Überlappungen, 0 Meldungen
last_m: 3272 Zeitpunkte, 29 Lücken, 0 Überlappungen, 0 Meldungen
```

Die Zahlen sind bei dir anders. Auf dem neuen Stand müssen Lücken, Überlappungen und Meldungen überall 0 sein. Abgebrochene Transaktionen (40001, 40P01) sind normal. Ein Lauf dauert ein bis zwei Minuten. Erweitere das Skript danach um Fälle aus Frage 2, die ihm fehlen.

## Aufgabe 2: `REPLICA IDENTITY` nach `DETACH` (`f46b22f4`)

1. Ist R2-4 behoben, auch wenn mehrere Partitionen `FULL` haben, die abgehängte Partition selbst Unterpartitionen hat oder die History partitioniert ist?
2. Hat die History der abgehängten Partition die richtige Identität?
3. Der neue Code sperrt dafür die gemeinsame History stärker als vorher. Führt das bei `DETACH` und `DETACH CONCURRENTLY` mit gleichzeitigen Änderungen an anderen Partitionen zu einer neuen Verklemmung?

## Aufgabe 3: Dokumentation (`8bf01261`)

Beschreibt der neue Absatz zu `pg_maintain_history()` in `func-info.sgml` das Verhalten richtig? Stimmt auch der neue Satz zu `TIME CONFLICT ADJUST` in `ddl.sgml`, der zu `ec80f53d` gehört?

## So berichtest du

`befunde/runde-3/bericht.md` hat diesen Aufbau:

1. **Urteil** in einer Zeile: keine Befunde, Befunde ohne Datenverlust, oder Befunde mit Datenverlust oder Rechteproblem.
2. **Stand:** geprüfter Commit und ob du gebaut und getestet hast.
3. **R2-1, R2-3 und R2-4:** je eine Zeile mit `behoben`, `teilweise behoben` oder `nicht behoben`, dazu Testfall und Ergebnis auf beiden Ständen.
4. **Belastungstest:** die Ausgabe auf beiden Ständen.
5. **Neue Befunde**, die schwersten zuerst, jeweils so:

```
### R3-<Nummer>: <ein Satz, was falsch ist>
- Schwere: kritisch | hoch | mittel | niedrig
- Herkunft: neu durch <Commit> | schon im Stand af662a68 | unklar
- Stelle: <Datei:Zeile, Funktion>
- Nachweis: ausgeführt | nur gelesen
- Ablauf: <SQL, Skript oder Spec, alle Sitzungen, vollständig im Bericht>
- Erwartet: <Ergebnis nach den Regeln>
- Tatsächlich: <Ergebnis oder Fehlermeldung>
- Ursache: <warum der Code das tut>
- Sicherheit der Aussage: hoch | mittel | niedrig
```

6. **Antworten** auf jede Frage der drei Aufgaben, kurz.
7. **Nicht geprüft:** alles, was offen blieb.

| Schwere | Bedeutung |
| --- | --- |
| kritisch | stiller Datenverlust, falsche Ergebnisse ohne Fehler, umgangene Rechte |
| hoch | Absturz, Verklemmung, Dump oder Replikation bricht im normalen Gebrauch |
| mittel | unnötiger Fehler oder falsches Verhalten in seltenen Fällen |
| niedrig | falsche Meldung, Dokumentation weicht ab |

Die letzte Zeile lautet `Bericht abgeschlossen`. Schreibe Abläufe vollständig in den Bericht, denn nur diese eine Datei wird weitergegeben.
