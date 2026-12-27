# Prüfauftrag, Runde 2: Bitemporale Erweiterung für PostgreSQL 19

Du prüfst fremden Code. Du suchst Fehler und meldest sie. Du änderst nichts.

In Runde 1 hast du den Stand `5491bd47` geprüft und 17 Befunde gemeldet. 15 davon waren Fehler und sollen jetzt behoben sein. Die Korrekturen stammen von einem KI-Modell und wurden noch von niemand anderem geprüft. Sie greifen in heikle Stellen ein: gleichzeitige Änderungen, Rechte und das Schreiben der History.

Diese Runde hat drei Teile:

1. **Teil A:** Sind die 15 Fehler wirklich behoben?
2. **Teil B:** Haben die neun neuen Commits neue Fehler eingebaut?
3. **Teil C:** Absturztests, die in Runde 1 fehlten.

Den ganzen Code noch einmal zu prüfen ist nicht nötig. Findest du nebenbei einen alten Fehler, melde ihn trotzdem.

## Regeln für dich

1. **Nur Befunde.** Ändere keine vorhandene Datei, committe nichts, öffne keinen Pull Request und kein Issue. Schreiben darfst du nur in den Ordner `befunde/runde-2/` im Checkout, in den Installationsordner `$HOME/pg-review2` und nach `/tmp`. Dateien, die beim Bauen und Testen entstehen, sind erlaubt.
2. **Die Berichte aus Runde 1** liegen vielleicht noch direkt in `befunde/` (`teil-1.md` bis `teil-9.md`, `gesamt.md`, Testdateien). Lies sie und nutze deine alten Testfälle. Ändere und lösche sie nicht. Sie bedeuten nicht, dass in dieser Runde schon etwas erledigt ist.
3. **Alles in einem Auftrag.** Bearbeite A, B und C nacheinander, ohne zwischendurch nachzufragen.
4. **Belege statt Vermutungen.** Jeder Befund nennt Datei und Zeile und den Weg, auf dem der Fehler eintritt. Führe wenn möglich einen Testfall aus.
5. **Ehrlich kennzeichnen.** Schreibe, ob du etwas ausgeführt oder nur gelesen hast. Findest du keinen Fehler, schreibe das und nenne, was du geprüft hast. Erfinde nichts.
6. **Miss mit zwei Ständen.** Ein Test, der auf dem neuen Stand besteht, beweist erst dann etwas, wenn er auf dem alten Stand scheitert.
7. **Entschiedenes und bekannte Lücken** (siehe unten) sind keine Befunde. Melde sie nur, wenn die Folgen schlimmer sind als dort beschrieben.
8. **Stil, Benennung und Formatierung** interessieren hier nicht.
9. **Beende nur Server und Prozesse, die du selbst gestartet hast**, immer über deren Datenverzeichnis oder Prozessnummer.

## Ablauf

1. Sieh nach, welche Berichte in `befunde/runde-2/` schon mit der Zeile `Teil abgeschlossen` enden. Beginne mit dem ersten, der fehlt.
2. Prüfe den Stand und baue, siehe unten.
3. Schreibe jeden Bericht sofort nach dem Teil: `teil-a.md`, `teil-b.md`, `teil-c.md`, jeweils in `befunde/runde-2/`. Die letzte Zeile lautet `Teil abgeschlossen`.
4. Schreibe zum Schluss `befunde/runde-2/gesamt.md`: Urteil, die Tabelle aus Teil A, alle neuen Befunde nach Schwere und was ungeprüft blieb. Gib diesen Bericht auch als Antwort aus.

Reicht die Sitzung nicht, nenne den letzten fertigen Teil. Kürze keinen Teil, nur um alle zu schaffen.

## Der Stand

Geprüft wird `af662a68`, der Endstand von `bitemporal/review-fixes`. Dieser Branch, `bitemporal/review`, enthält genau diesen Code und dazu nur `GEMINI.md` und `GEMINI-RUNDE-1.md`. Kontrolliere das zuerst:

```bash
git merge-base --is-ancestor af662a68 HEAD && git diff --stat af662a68 HEAD
```

Erwartet: genau die zwei Dateien. Kommt ein Fehler oder mehr, ist der Checkout veraltet. Dann `git pull --ff-only` ausführen. Geht auch das nicht, brich ab und melde es.

Alle Änderungen seit Runde 1: `git diff 5491bd47 af662a68`. Einzeln:

| Commit | Inhalt | Befunde |
| --- | --- | --- |
| `cd2af737` | `WHERE CURRENT OF` auf Tabellen mit Periode | B1.1 |
| `9ad03165` | Temporale Fremdschlüssel, Prüfung wiederholen | B1.2 |
| `1ea1c422` | Alte Versionen anderer Partitionen verbergen | B2.1 |
| `9c0b1bbe` | Wer Protokolleinträge eingespielt hat | B2.2 |
| `c82ad1d6` | Warnung bei `REVOKE`, Fehlermeldung zur Mindestfrist | B2.3, B2.5 |
| `2d55992c` | History innerhalb eines Befehls | B3.1, B3.2 |
| `4d09b19b` | History partitionierter Tabellen, Replica Identity | B3.3, B4.2, B4.3 |
| `31bd95d3` | `GRANT` in `pg_dump` | B4.1 |
| `af662a68` | Wartung der History | B5.1 bis B5.4 |

Begriffe, Regeln und die älteren bekannten Lücken stehen in `GEMINI-RUNDE-1.md`.

## Entschieden: kein Befund

- **B2.3:** Der Eigentümer kann die alten Versionen seiner Tabelle immer lesen, auch nach `REVOKE`. Neu ist nur eine Warnung bei `REVOKE SELECT HISTORY`. Bei `REVOKE ALL` kommt bewusst keine.
- **B2.4:** Für das direkte Lesen der History-Tabelle genügt `SELECT HISTORY`. `SELECT` ist nur für `SELECT ... FOR SYSTEM_TIME` zusätzlich nötig. Die Tabelle der Rechte in `GEMINI-RUNDE-1.md`, Teil 2, verlangt an dieser Stelle zu viel. Maßgeblich ist die Dokumentation in `ddl.sgml`.

## Neue bekannte Lücken

- Flüchtige Funktionen in `SET` und `WHERE` sehen alte Versionen desselben Befehls noch nicht. Trigger und `RETURNING` sehen sie.
- Eine ältere `REPEATABLE READ`-Transaktion, die `<name>_history` direkt mit einer oberen Grenze für `sys_end` liest, findet Zeilen nicht, die die Wartung inzwischen aus der Default-Partition verschoben hat. Mit `FOR SYSTEM_TIME` findet sie sie.
- `REPLICA IDENTITY USING INDEX` hat für die History keine Entsprechung.
- Autovacuum löscht bei Höchstfristen ab einem Tag weiterhin tageweise. Nur `pg_maintain_history()` ist genau.
- Das neue `pg_dump` und damit `pg_upgrade` können Server mit einem Zwischenstand der Pakete P4a bis P9 nicht sichern, weil dort die neuen Katalogspalten fehlen.
- Die Laufzeit wurde nach den Korrekturen nicht neu gemessen.

## Bauen

PostgreSQL läuft nicht als `root`. Nötig sind ein C-Compiler, `make`, `bison`, `flex`, `perl` und das Perl-Modul `IPC::Run`.

**Neuer Stand.** Liegt schon ein Checkout vor, entfällt `git clone`. `make clean` ist dann Pflicht, denn Katalog und Header haben sich geändert, und das Makefile verfolgt diese Abhängigkeiten ohne `--enable-depend` nicht.

```bash
git clone --depth 90 --branch bitemporal/review https://github.com/rpx99/postgres bitemporal-review
cd bitemporal-review
export NEU="$HOME/pg-review2"
./configure --prefix="$NEU" --enable-cassert --enable-debug \
    --enable-tap-tests --enable-injection-points --without-icu --without-readline
make -s clean
make -s -j"$(nproc)" world-bin
make -s install-world-bin
mkdir -p befunde/runde-2
```

**Alter Stand zum Vergleich.** Aus Runde 1 liegt er meist noch in `$HOME/pg-review`. Fehlt er, baue ihn in einem eigenen Ordner:

```bash
export ALT="$HOME/pg-review"
if [ ! -x "$ALT/bin/postgres" ]; then
  git worktree add --detach /tmp/pg-alt 5491bd47
  (cd /tmp/pg-alt && ./configure --prefix="$ALT" --enable-cassert --enable-debug \
      --enable-injection-points --without-icu --without-readline \
    && make -s -j"$(nproc)" world-bin && make -s install-world-bin)
fi
```

**Zwei Server**, beide mit neuen Datenverzeichnissen. Das Verzeichnis aus Runde 1 passt nicht zum neuen Stand.

```bash
"$NEU/bin/initdb" -A trust -D /tmp/review2-neu
"$NEU/bin/pg_ctl" -w -D /tmp/review2-neu -o "-p 5545 -k /tmp -c listen_addresses=" -l /tmp/review2-neu.log start
"$ALT/bin/initdb" -A trust -D /tmp/review2-alt
"$ALT/bin/pg_ctl" -w -D /tmp/review2-alt -o "-p 5547 -k /tmp -c listen_addresses=" -l /tmp/review2-alt.log start
```

Eigene Abläufe mit mehreren Sitzungen, einmal je Server:

```bash
for p in 5547 5545; do
  src/test/isolation/isolationtester "host=/tmp port=$p dbname=postgres" < befunde/runde-2/probe.spec
done
```

**Vorhandene Tests**, nacheinander ausführen:

```bash
make -C src/test/regress check
make -C src/test/isolation check
make -C src/bin/pg_dump check PROVE_TESTS=t/012_system_versioning.pl
make -C src/bin/pg_upgrade check PROVE_TESTS=t/010_system_versioning.pl
make -C src/test/subscription check PROVE_TESTS="t/039_system_versioning.pl t/040_system_versioning_history.pl"
make -C src/test/recovery check PROVE_TESTS=t/062_system_time.pl
make -C src/test/modules/test_misc check PROVE_TESTS="t/018_on_overlap_concurrency.pl t/019_history_maintenance.pl"
```

Diese Tests bestehen. Wiederhole sie nicht nur, sondern suche Fälle, die ihnen fehlen.

## Teil A: Sind die Fehler behoben?

Stelle jeden Befund auf dem alten Stand nach und führe denselben Ablauf auf dem neuen aus. Nimm deine Testfälle aus Runde 1, falls sie noch in `befunde/` liegen. Ändere jeden danach mindestens einmal ab, etwa eine andere Isolationsstufe, eine partitionierte Tabelle oder ein `DELETE` statt eines `UPDATE`. So fällt auf, wenn nur der gemeldete Einzelfall behoben wurde.

| Befund | Fehler im alten Stand | Muss jetzt gelten |
| --- | --- | --- |
| B1.1 | `UPDATE` und `DELETE ... WHERE CURRENT OF` auf einer Tabelle mit `PERIOD` folgten einer fremden Änderung zur neuesten Version und verloren Reste | 40001 bei jeder fremden Änderung seit dem Lesen durch den Cursor. Kein Fehler bei Rollback, bloßer Zeilensperre oder Änderung durch die eigene Transaktion |
| B1.2 | `INSERT` ins Kind, gleichzeitig `FOR PORTION OF` auf der Elternzeile: falscher Fehler `23503` | In `READ COMMITTED` gelingt der Befehl, wenn der Zeitraum abgedeckt ist. Ist er es nicht, kommt weiterhin `23503`. In `REPEATABLE READ` kommt 40001 |
| B2.1 | Wer nur Rechte auf eine Partition hatte, las mit einer billigen eigenen Funktion alte Versionen anderer Partitionen | Keine Funktion und keine Policy sieht Zeilen anderer Partitionen |
| B2.2 | Jeder konnte über eine eigene Tabelle Einträge in `pg_history_erasure` für fremde Tabellen und Rollen anlegen | Tabellenname stimmt, `herestored` und `vgrestored` nennen die einspielende Rolle, wenn sie kein Superuser ist |
| B2.5 | Die Fehlermeldung zur Mindestfrist verriet `sys_end` | Den Zeitpunkt sieht nur, wer `SELECT HISTORY` hat |
| B3.1 | `INSERT ... ON OVERLAP REPLACE` mit `TIME CONFLICT ADJUST` hinterließ Lücken und doppelte Versionen | Neue Zeile und Reste beginnen genau dann, wenn die alten Versionen enden |
| B3.2 | `BEFORE ROW`-Trigger sahen alte Versionen früherer Zeilen desselben Befehls nicht, `DELETE HISTORY` darin ließ sie stehen | Trigger und flüchtige Funktionen in `RETURNING` sehen und löschen sie |
| B3.3 | `UNLOGGED`-Partitionen an versionierten Tabellen | Werden auf jedem Weg abgelehnt |
| B4.1 | `pg_dump` schrieb `GRANT ALL,SELECT HISTORY,...` | Jeder Dump lässt sich einspielen, die Rechte sind danach gleich |
| B4.2 | Zeilenfilter und `REPLICA IDENTITY FULL` blockierten `DELETE HISTORY`, `REDACT HISTORY`, `ERASE` und die Höchstfrist | Alle vier gelingen |
| B4.3 | `UNIQUE`-Indizes einzelner Partitionen wurden bei der Prüfung der History übergangen | `SET SYSTEM VERSIONING (HISTORY TABLE ...)` und `pg_check_versioning()` finden Verstöße |
| B5.1 | Die Wartung entfernte Partitionen, die ältere Snapshots noch lesen | Die Partition bleibt, bis niemand ihre Zeilen mehr sehen kann |
| B5.2 | 40P01 zwischen Wartung und Transaktionen, die schreiben und danach `ALTER TABLE` ausführen | Keine Verklemmung |
| B5.3 | `pg_maintain_history()` rundete die Höchstfrist auf Tage | Abgelaufene Versionen sind nach dem Aufruf weg, auch bei Tagen und Monaten |
| B5.4 | Frühe Rücksprünge ließen eine GUC-Ebene offen | Auf allen Wegen geschlossen |

Bericht: eine Zeile je Befund mit dem Urteil `behoben`, `teilweise behoben` oder `nicht behoben`, dazu Testfall, Ergebnis auf altem und neuem Stand und deine Abwandlung.

## Teil B: Neue Fehler in den Korrekturen

Lies jeden Commit vollständig mit `git show`, dazu die Aufrufer der geänderten Funktionen. Die Fragen sind Startpunkte, keine Grenzen.

**`cd2af737`, `TidCheckCursorRow()` in `nodeTidscan.c`**

1. Gibt es Fälle mit falschem 40001 oder mit übersehener Änderung? Denke an MultiXact, Savepoints mit Rollback, Cursor `FOR UPDATE`, `WITH HOLD`, Partitionen, Partitionswechsel, Vererbung und Views.
2. Der Test auf eine Periode läuft beim Start des Plans. Stimmt er für jede Partition und für gespeicherte Pläne?
3. Bleibt eine Sperre oder ein Buffer hängen?

**`9ad03165`, Wiederholung in `ri_PerformCheck()` und `ri_TemporalLostPeriod()`**

1. Kann eine Wiederholung einen echten Verstoß verdecken, bei `NO ACTION`, `RESTRICT`, `CASCADE` oder `SET NULL`?
2. Was geschieht nach zehn Wiederholungen unter dauernder Last? Kommt dann ein falscher Fehler, und ist das vertretbar?
3. Stimmen Snapshots, Speicher und die Freigabe gespeicherter Pläne, wenn eine Wiederholung mit einem Fehler endet?
4. Leiden normale Fremdschlüssel ohne `PERIOD` in Ergebnis oder Laufzeit?

**`1ea1c422`, `securityQuals` in `rewritePeriod.c` und `rewriteHandler.c`**

1. Ist die Reihenfolge richtig, wenn Partitionsbedingung, RLS der Partition und eine `security_barrier`-View zusammenkommen?
2. Gilt das auch für mehrstufige, Hash- und Default-Partitionen, `NULL` im Partitionsschlüssel, `COPY (SELECT ...)`, `default_system_time` und vorbereitete Anweisungen nach einem Rollenwechsel?
3. Verraten `EXPLAIN ANALYZE`, Fehlermeldungen oder Statistik weiter etwas über andere Partitionen?
4. Fehlen jetzt Zeilen, die zur Partition gehören?

**`9c0b1bbe`, eingespielte Protokolleinträge**

1. `pg_restore_versioning_gap()` ist nicht mehr `STRICT`. Führt irgendein `NULL` zu Absturz oder unsinnigem Eintrag?
2. Lassen sich Rolle oder Tabelle weiter fälschen, etwa über `SECURITY DEFINER`, `SET ROLE`, Umbenennen oder Eigentümerwechsel?
3. Bleiben die Angaben nach mehrfachem Dump und Einspielen gleich, als Eigentümer und als Superuser?

**`c82ad1d6`, Warnung und Fehlermeldung**

1. Kommt die Warnung, wenn sie soll, und nur dann? Denke an Spaltenrechte, `ALL TABLES IN SCHEMA`, `PUBLIC`, Partitionen und `ALTER DEFAULT PRIVILEGES`.

**`2d55992c`, `nodeModifyTable.c` und `execVersioning.c`**

Das ist der riskanteste Commit. Alle Zeitkonflikte werden jetzt vor der ersten Änderung geklärt, danach werden generierte Spalten, `WITH CHECK OPTION` und Constraints neu berechnet.

1. Stimmt das bei mehreren Quellzeilen im selben Befehl, Partitionen, mehreren Überschneidungen und Zeilen, die dieselbe Transaktion schon geändert hat?
2. Werden flüchtige Funktionen oder Trigger dadurch doppelt ausgeführt? Entstehen doppelte Fehler oder Warnungen?
3. `ExecVersioningFlush()` läuft jetzt vor jedem `BEFORE ROW`-Trigger und vor `RETURNING` mit flüchtigen Funktionen. Kann das eine Version doppelt oder zu früh schreiben, wenn der Trigger die Zeile verwirft, selbst ändert oder einen Fehler auslöst, den ein Savepoint abfängt?
4. Gehen verschachtelte Befehle in Triggern, `MERGE`, `ON CONFLICT DO UPDATE` und datenändernde CTEs weiter richtig?
5. Wie viel langsamer wird ein `UPDATE` vieler Zeilen mit `BEFORE ROW`-Trigger? Vergleiche beide Stände.

**`4d09b19b`, `tablecmds.c` und `historycheck.c`**

1. Bleibt die Replica Identity der History richtig nach jeder Folge von `REPLICA IDENTITY`, `ADD` und `DROP PRIMARY KEY`, `ATTACH`, `DETACH` und Dump?
2. Führt der Wechsel auf `FULL` zu fehlenden oder doppelten Löschungen beim Abonnenten, etwa bei zwei gleichen alten Versionen oder partitionierter History?
3. Prüft `CheckKey()` mit der Partitionsbedingung richtig bei anderer Spaltenreihenfolge, gelöschten Spalten, `NULLS NOT DISTINCT` und Unterpartitionen?
4. Lässt sich eine `UNLOGGED`-Partition doch noch erreichen, etwa mit `CREATE TABLE ... LIKE`, `SET UNLOGGED` vor `ATTACH`, Unterpartitionen oder `pg_restore`?

**`31bd95d3`, `parseAclItem()` in `dumputils.c`**

1. Stimmen die Rechte nach Dump und Einspielen für Tabellen, Spalten, Sequenzen, Views und Default-Rechte, mit und ohne `WITH GRANT OPTION`, auch bei entzogenen Rechten des Eigentümers?
2. Hat sich der Dump gewöhnlicher Tabellen geändert? Vergleiche beide Stände an einer Datenbank ohne Versionierung.

**`af662a68`, `historymaint.c`**

`LockHistoryForMaintenance()` nimmt Sperren in neuer Reihenfolge und versucht es notfalls erneut.

1. Gibt es noch eine Verklemmung oder eine Endlosschleife? Denke an zwei Wartungen, `ALTER TABLE`, `ERASE`, `DROP TABLE`, `ATTACH`, `SET SYSTEM VERSIONING`, `LOCK TABLE` und Wartung innerhalb einer eigenen Transaktion.
2. Kann die Tabelle oder ihre History zwischen Freigabe und erneuter Sperre wechseln, sodass die falsche Tabelle bearbeitet wird?
3. Kann eine Partition verschwinden, in die gleichzeitig geschrieben wird?
4. Bleibt eine leere Partition für immer liegen?
5. Bleiben nach einem Fehler oder Abbruch Sperren, Rolle oder Einstellungen verändert?

## Teil C: Absturztests

Die Regeln: Nach jedem Absturz passen Haupttabelle und History zusammen. Bestätigte Transaktionen sind vollständig da, unbestätigte gar nicht. Neue Systemzeiten sind später als alle gespeicherten.

**Grundtest.** Das Skript bricht den Server unter Last wiederholt mit `SIGKILL` ab, startet neu und prüft jede Version. Speichere es als `befunde/runde-2/absturz.sh`:

```bash
#!/bin/bash
# Bricht den Server unter Last immer wieder hart ab und prüft danach die History.
# Aufruf: absturz.sh [Runden]; braucht den bin-Ordner der Installation im PATH
D=/tmp/review2-crash; export PGHOST=/tmp PGPORT=5546 PGDATABASE=postgres
pg_ctl -s -D $D -m immediate stop 2>/dev/null; rm -rf $D
initdb -A trust -D $D >/dev/null || exit 1
cat >> $D/postgresql.conf <<'EOF'
port = 5546
unix_socket_directories = '/tmp'
listen_addresses = ''
checkpoint_timeout = 30s
autovacuum_naptime = 1s
EOF
pg_ctl -s -w -D $D -l $D.log start || exit 1
psql -Xq <<'EOF'
CREATE TABLE acc (id int PRIMARY KEY, n int NOT NULL)
  WITH SYSTEM VERSIONING (HISTORY PARTITION BY SYSTEM_TIME INTERVAL '1 year');
INSERT INTO acc SELECT g, 0 FROM generate_series(1, 50) g;
EOF
cat > $D.sql <<'EOF'
\set id random(1, 50)
BEGIN;
UPDATE acc SET n = n + 1 WHERE id = :id;
COMMIT;
EOF
for i in $(seq ${1:-10}); do
  pgbench -n -c 8 -j 2 -T 60 --max-tries=100 -f $D.sql >/dev/null 2>&1 &
  sleep $((RANDOM % 4 + 1)).$((RANDOM % 10))
  kill -9 $(head -1 $D/postmaster.pid)
  wait
  # Nach SIGKILL beenden sich die übrigen Prozesse erst nach und nach. Solange
  # lehnt der Server den Start ab. Die Datei postmaster.pid nie selbst löschen.
  for t in $(seq 30); do
    pg_ctl -s -w -D $D -l $D.log start 2>/dev/null && break
    sleep 1
  done
  pg_ctl -s -D $D status >/dev/null || { echo "Runde $i: kein Neustart"; exit 1; }
  # Jede Änderung zählt n um 1 hoch. Also muss es zu jeder Zeile genau die
  # Versionen 0 bis n geben, und jede endet, wenn die nächste beginnt.
  psql -XAt <<EOF
WITH v AS (
  SELECT id, n, sys_start, sys_end,
         lead(n) OVER w AS n2, lead(sys_start) OVER w AS s2
    FROM acc FOR SYSTEM_TIME ALL WINDOW w AS (PARTITION BY id ORDER BY sys_start))
SELECT 'Runde $i: ' || count(*) || ' Versionen, '
       || count(*) FILTER (WHERE n2 <> n + 1 OR s2 <> sys_end
                           OR (n2 IS NULL AND sys_end <> 'infinity')) || ' Fehler, '
       || (SELECT count(*) FROM pg_check_versioning('acc')) || ' Meldungen'
  FROM v;
EOF
done
pg_ctl -s -D $D -m fast stop
```

Aufruf und Ergebnis auf dem Rechner des Entwicklers:

```bash
PATH="$NEU/bin:$PATH" bash befunde/runde-2/absturz.sh 20
```

```
Runde 1: 6466 Versionen, 0 Fehler, 0 Meldungen
Runde 2: 11476 Versionen, 0 Fehler, 0 Meldungen
```

Die Anzahl der Versionen ist bei dir anders. Fehler und Meldungen müssen 0 sein. Prüfe zuerst, dass das Skript Fehler überhaupt erkennt: Lösche in einer Kopie vor der Abfrage einzelne Versionen mit `DELETE HISTORY`.

**Weitere Fälle.** Schreibe dafür eigene Skripte nach demselben Muster und wähle die Abbruchzeit zufällig, mit mindestens 10 Runden je Fall. Suche danach auch im Serverlog nach `PANIC` und `TRAP`.

1. **Bestätigte Transaktionen:** Der Client schreibt nach jedem `COMMIT` mit, was er bestätigt bekam. Fehlt davon nach dem Neustart etwas in Haupttabelle oder History?
2. **Wartung:** Abbruch, während `pg_maintain_history()` viele Zeilen aus der Default-Partition verschiebt, Partitionen anlegt, leert oder entfernt.
3. **Löschen:** Abbruch während `ERASE`, `DELETE HISTORY` und `REDACT HISTORY`. Passen Daten und `pg_history_erasure` zusammen?
4. **Schemaänderungen:** Abbruch während `ATTACH`, `DETACH`, `SET SYSTEM VERSIONING` und `DROP SYSTEM VERSIONING` auf Tabellen mit vielen alten Versionen.
5. **Vorbereitete Transaktionen:** `PREPARE TRANSACTION`, Absturz, Neustart, neue Änderungen an anderen Zeilen, dann `COMMIT PREPARED`. Ist `pg_system_time_horizon()` zwischendurch richtig?
6. **Uhr zurückgestellt:** Absturz, danach Neustart mit früherer Uhrzeit, falls du das ohne Eingriff in den Rechner kannst, etwa mit `faketime`. Es muss 40001 kommen, keine Version mit `sys_start >= sys_end`.
7. **Standby:** Absturz des Primärservers unter Last, dann den Standby hochstufen. Gleiche Prüfungen dort.
8. **Logische Replikation:** Abbruch mit `SIGKILL` beim Abonnenten während der ersten Synchronisation und danach bei laufenden Änderungen. Fehlt eine Version, oder ist eine doppelt?
9. **Autovacuum:** Abbruch des Autovacuum-Prozesses während der Wartung, nicht des ganzen Servers. PostgreSQL startet dann alle Sitzungen neu.

Was auf deinem Rechner nicht geht, führst du unter „nicht geprüft“ auf.

## So berichtest du

Beginne jeden Bericht mit einer Zeile Urteil (keine Befunde, Befunde ohne Datenverlust, Befunde mit Datenverlust oder Rechteproblem). Dann der geprüfte Commit und ob du gebaut und getestet hast. Neue Befunde heißen `R2-1`, `R2-2` und so weiter, die schwersten zuerst:

```
### R2-<Nummer>: <ein Satz, was falsch ist>
- Schwere: kritisch | hoch | mittel | niedrig
- Herkunft: neu durch <Commit> | schon im Stand 5491bd47 | unklar
- Stelle: <Datei:Zeile, Funktion>
- Nachweis: ausgeführt | nur gelesen
- Ablauf: <SQL, Skript oder Spec-Datei, alle Sitzungen, vollständig>
- Erwartet: <Ergebnis nach den Regeln>
- Tatsächlich: <Ergebnis oder Fehlermeldung>
- Ursache: <warum der Code das tut>
- Sicherheit der Aussage: hoch | mittel | niedrig
```

| Schwere | Bedeutung |
| --- | --- |
| kritisch | stiller Datenverlust, falsche Ergebnisse ohne Fehler, umgangene Rechte |
| hoch | Absturz, Verklemmung, Dump oder Replikation bricht im normalen Gebrauch |
| mittel | unnötiger Fehler oder falsches Verhalten in seltenen Fällen |
| niedrig | falsche Meldung, Dokumentation weicht ab |

Schließe mit einer kurzen Antwort auf jede Frage des Teils und einer Liste dessen, was du nicht geprüft hast. Fertig bist du erst, wenn `teil-a.md`, `teil-b.md`, `teil-c.md` und `gesamt.md` in `befunde/runde-2/` vorliegen.
