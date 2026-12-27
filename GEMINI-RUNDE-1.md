# Runde 1 (erledigt): Bitemporale Erweiterung für PostgreSQL 19

> **Nur zum Nachschlagen.** Dieser Auftrag ist abgeschlossen. Der aktuelle Auftrag steht in `GEMINI.md`. Von hier gelten nur noch die Begriffe, die Abschnitte „Das muss gelten“ und „Bekannte Lücken“ sowie die Form der Befunde, soweit `GEMINI.md` nichts anderes sagt. Commits, Pfade und Ablauf unten beziehen sich auf den alten Stand `5491bd47`.

Du prüfst fremden Code. Du suchst Fehler und meldest sie. Du änderst nichts.

Dieser Branch enthält PostgreSQL 19 (`REL_19_STABLE`) mit einer Erweiterung im Kern: Gültigkeitszeiten (`PERIOD FOR`, `FOR PORTION OF`), Systemversionierung mit History-Tabellen, Zeitreisen, eigene Rechte für alte Versionen und deren Löschung. Der Code wurde von einem KI-Modell geschrieben und getestet. Du bist die unabhängige zweite Prüfung.

## Regeln für dich

1. **Nur Befunde.** Ändere keine vorhandene Datei, committe nichts, öffne keinen Pull Request und kein Issue. Schreiben darfst du nur in den neuen Ordner `befunde/` im Checkout, für Berichte und eigene Testdateien, sowie in den Installationsordner und nach `/tmp`. Dateien, die beim Bauen und Testen entstehen, sind erlaubt.
2. **Alles in einem Auftrag.** Prüfe alle neun Teile in der angegebenen Reihenfolge, die riskantesten zuerst. Frage zwischen den Teilen nicht nach, sondern arbeite weiter, siehe „Ablauf“.
3. **Belege statt Vermutungen.** Jeder Befund nennt Datei und Zeile und den Weg, auf dem der Fehler eintritt. Führe wenn möglich einen Testfall aus.
4. **Ehrlich kennzeichnen.** Schreibe zu jedem Befund, ob du ihn ausgeführt oder nur im Code gelesen hast. Kannst du nicht bauen, lies nur und sage das am Anfang des Berichts.
5. **Nichts erfinden.** Findest du in einem Bereich keinen Fehler, schreibe das und nenne, was du gelesen hast.
6. **Bekannte Lücken sind keine Befunde.** Sie stehen bei jedem Teil. Melde sie nur, wenn die Folgen schlimmer sind als dort beschrieben.
7. **Vorhandenen PostgreSQL-Code** prüfst du nur dort, wo die Erweiterung ihn ändert oder sich auf ihn verlässt.
8. **Stil, Benennung und Formatierung** interessieren hier nicht. Es geht um falsche Ergebnisse, verlorene Daten, umgangene Rechte, Abstürze und Verklemmungen.

## Ablauf

1. Sieh nach, welche Berichte `befunde/teil-1.md` bis `befunde/teil-9.md` schon vollständig vorliegen. Beginne mit dem ersten, der fehlt. So geht nach einer Unterbrechung nichts verloren.
2. Baue einmal und starte den eigenen Server.
3. Lies für jeden Teil den Abschnitt unten, den Code und die vorhandenen Tests. Beantworte die Fragen und führe eigene Testfälle aus.
4. Schreibe den Bericht sofort nach jedem Teil in `befunde/teil-<Nummer>.md`, erst dann beginne den nächsten. Ein vollständiger Bericht endet mit der Zeile `Teil abgeschlossen`.
5. Prüfe nach Teil 9 das Zusammenspiel: Fälle, in denen mehrere Teile gleichzeitig wirken, etwa `FOR PORTION OF` auf einer partitionierten, versionierten Tabelle mit Fremdschlüssel, RLS und gleichzeitigem `ERASE`.
6. Schreibe `befunde/gesamt.md`: Urteil, alle Befunde aus allen Teilen nach Schwere sortiert und was ungeprüft blieb. Gib diesen Bericht auch als Antwort aus.

Fertig bist du erst, wenn alle neun Teilberichte und `befunde/gesamt.md` vorliegen. Reicht die Sitzung nicht, nenne den letzten fertigen Teil. Kürze keinen Teil, nur um alle zu schaffen.

## Der Stand

Basis ist der PostgreSQL-Commit `ca30c04b`. Darauf folgen die Pakete, jedes baut auf dem vorigen auf. Geprüft wird immer der Endstand `5491bd47`. Dieser Branch fügt nur die Datei `GEMINI.md` hinzu. Die Bereiche zeigen, welche Änderung zu welchem Teil gehört. Spätere Pakete haben Code aus früheren teilweise geändert, sieh deshalb immer auch in den Endstand.

| Teil | Inhalt | Änderung ansehen |
| --- | --- | --- |
| 1 (P1b) | Gleichzeitige Änderungen | `git show 02a511ce 63864c61 36e1d05d 1e928db1` |
| 2 (P6) | Rechte und Löschen | `git diff a0eb9af2 c0dba44f`, dazu `git show 74143db7 082d5c81` |
| 3 (P4a, P4b) | Schreiben der History | `git diff 7cbe5430 15afda09` und `git diff 15afda09 5c86d95c` |
| 4 (P7) | Dump, Upgrade, Replikation | `git diff c0dba44f 943c4cfb`, dazu `git show 1a411e29` |
| 5 (P9) | Fristen und Partitionen der History | `git diff 9164b682 5491bd47` |
| 6 (P2, P3) | Perioden und Constraints | `git diff 1e928db1 7cbe5430` |
| 7 (P1a, P1c, P1d) | Zeitabschnitte ändern und einpassen | `git diff ca30c04b 1e928db1` |
| 8 (P5) | Zeitreisen | `git diff 5c86d95c a0eb9af2` |
| 9 (P8) | Temporale Joins und Aggregation | `git diff 943c4cfb 9164b682` |

Die Dokumentation für Anwender liegt in `doc/src/sgml/`, vor allem in `ddl.sgml`, `dml.sgml`, `mvcc.sgml`, `logical-replication.sgml` und `ref/`. Widersprechen sich Code und Dokumentation, ist das ein Befund.

## Begriffe

- **`PERIOD FOR v (f, t)`**: Gültigkeitszeit aus zwei Spalten. Der Beginn gehört dazu, das Ende nicht. Ein offenes Ende ist `infinity`.
- **`UPDATE ... FOR PORTION OF v FROM a TO b`**: ändert nur diesen Zeitabschnitt. Die Zeile wird geteilt, die Reste außerhalb des Abschnitts werden als neue Zeilen eingefügt. `DELETE` geht genauso.
- **`INSERT ... ON OVERLAP { ERROR | REPLACE | FILL }`**: regelt, was bei Überschneidung mit vorhandenen Zeilen geschieht.
- **`WITH SYSTEM VERSIONING`**: Jede Änderung legt die alte Fassung mit `sys_start` und `sys_end` in der Tabelle `<name>_history` ab. In der Haupttabelle ist `sys_end` immer `infinity`.
- **Systemzeit**: genau eine je Transaktion, vergeben beim ersten Schreiben.
- **40001**: Serialisierungsfehler. Die Anwendung soll die Transaktion wiederholen.

## Bauen und testen

Nötig sind ein C-Compiler, `make`, `bison`, `flex`, `perl` und für die TAP-Tests das Perl-Modul `IPC::Run`. PostgreSQL läuft nicht als `root`, nimm einen normalen Benutzer. Liegt schon ein Checkout vor, entfällt der erste Befehl.

```bash
git clone --depth 70 --branch bitemporal/review https://github.com/rpx99/postgres bitemporal-review
cd bitemporal-review
export INST="$HOME/pg-review"
./configure --prefix="$INST" --enable-cassert --enable-debug \
    --enable-tap-tests --enable-injection-points --without-icu --without-readline
make -s -j"$(nproc)" world-bin
make -s install-world-bin
mkdir -p befunde
```

Vorhandene Tests, nacheinander ausführen:

```bash
make -C src/test/regress check-tests TESTS="test_setup create_index system_versioning"
make -C src/test/isolation check
make -C src/bin/pg_dump check PROVE_TESTS=t/012_system_versioning.pl
```

Eigener Server und eigene Abläufe mit mehreren Sitzungen:

```bash
export PATH="$INST/bin:$PATH"
initdb -A trust -D /tmp/review-data
pg_ctl -w -D /tmp/review-data -o "-p 5544 -k /tmp -c listen_addresses=" -l /tmp/review.log start
psql -h /tmp -p 5544 -d postgres
src/test/isolation/isolationtester "host=/tmp port=5544 dbname=postgres" < befunde/probe.spec
```

Beispiel für `befunde/probe.spec`:

```
setup
{
  CREATE TABLE p (id int, f date, t date, x int, PERIOD FOR v (f, t));
  INSERT INTO p VALUES (1, '2026-01-01', '2027-01-01', 0);
}
teardown { DROP TABLE p; }

session s1
step b1 { BEGIN; }
step u1 { UPDATE p FOR PORTION OF v FROM '2026-02-01' TO '2026-03-01' SET x = 1; }
step c1 { COMMIT; }

session s2
step u2 { UPDATE p FOR PORTION OF v FROM '2026-10-01' TO '2026-11-01' SET x = 2; }
step q2 { SELECT id, f, t, x FROM p ORDER BY f; }

permutation b1 u1 u2 c1 q2
```

Erwartet: `u2` wartet und endet nach `c1` mit `could not serialize access due to concurrent update`. Danach stehen drei Zeilen in der Tabelle, nur der Februar hat `x = 1`.

Die vorhandenen Tests bestehen. Wiederhole sie nicht nur, sondern suche Fälle, die ihnen fehlen.

## Teil 1: Gleichzeitige Änderungen (P1b)

**Das muss gelten**

- Hat eine andere Transaktion eine Zielzeile von `FOR PORTION OF` geändert oder gelöscht und committet, endet der Befehl mit 40001, auf jeder Isolationsstufe.
- Bei Tabellen mit `PERIOD FOR` gilt das für jedes `UPDATE`, `DELETE` und `MERGE`.
- Rollt die andere Transaktion zurück, läuft der Befehl normal weiter.
- Kein Befehl meldet 0 Zeilen, weil er Reste einer gerade geteilten Zeile übersehen hat.

Der Grund: Die Reste einer geteilten Zeile hängen nicht an der Versionskette der alten Zeile. Wer in `READ COMMITTED` nur der Kette folgt, übersieht sie.

**Hier lesen**

- `src/include/executor/executor.h`: `ExecFailOnConcurrentChange()`
- `src/backend/executor/execMain.c`: `InitResultRelInfo()`, setzt `ri_hasPeriod`
- `src/backend/executor/nodeModifyTable.c`: alle Stellen mit `ExecFailOnConcurrentChange`, `TM_Updated`, `TM_Deleted` und `EvalPlanQual`
- `src/backend/commands/trigger.c`: `GetTupleForTrigger()`
- `src/backend/utils/adt/ri_triggers.c`: Aktionen von Fremdschlüsseln

**Fragen**

1. Gibt es einen Weg zu einer Zielzeile, der die Regel umgeht und die neueste Version weiterverarbeitet?
2. Was geschieht bei `SELECT ... FOR UPDATE` und danach `FOR PORTION OF` in derselben Transaktion, mit Savepoints oder geteilten Zeilensperren (MultiXact)?
3. Gilt die Regel, wenn ein `BEFORE ROW`-Trigger dieselbe Zeile oder ihre Reste ändert?
4. Gilt sie, wenn eine Zeile gleichzeitig die Partition wechselt? Stimmt `ri_hasPeriod` für jede Partition, auch nach `ATTACH PARTITION`?
5. Kann ein gespeicherter Plan ohne die strenge Regel laufen, wenn gleichzeitig eine `PERIOD` hinzukommt?
6. Können `CASCADE` und `SET NULL` auf Zeitabschnitten Reste übersehen?
7. Gibt es Fälle, in denen 40001 ohne echten Konflikt kommt und auch beim Wiederholen bleibt?

**Vorhandene Tests:** `src/test/isolation/specs/` mit `for-portion-of-conflict`, `for-portion-of`, `period-conflict`, `period-constraint`, `on-overlap`, dazu `src/test/modules/test_misc/t/018_on_overlap_concurrency.pl`.

**Bekannte Lücken**

- Tabellen, die nur eine Bereichsspalte und keine `PERIOD` haben: Ein `UPDATE` oder `DELETE` ohne `FOR PORTION OF` übersieht in `READ COMMITTED` weiterhin Reste. Das ist so entschieden.
- Zeilen, die nach dem Start eines Befehls eingefügt werden, sieht er in `READ COMMITTED` nicht. Das ist normales PostgreSQL.
- `SELECT ... FOR UPDATE` und `INSERT ... ON CONFLICT` arbeiten unverändert mit der neuesten Version.
- `ON OVERLAP FILL` kann mit einem gleichzeitigen `FOR PORTION OF` unterhalb von `SERIALIZABLE` ein Ergebnis liefern, das keiner Reihenfolge entspricht.

## Teil 2: Rechte und Löschen (P6)

**Das muss gelten**

| Befehl | Nötiges Recht an der versionierten Tabelle |
| --- | --- |
| Aktuellen Stand lesen | `SELECT` |
| Alte Versionen lesen, auch direkt aus der History-Tabelle, einer Partition davon oder mit `default_system_time` | `SELECT` und `SELECT HISTORY` |
| `DELETE HISTORY`, `REDACT HISTORY` | `DELETE HISTORY`, mit `WHERE` zusätzlich `SELECT HISTORY` für die Spalten der Bedingung |
| `ERASE` | `DELETE` und `DELETE HISTORY`, dazu die Leserechte für die Spalten der Bedingung |
| `INSERT ... OVERRIDING SYSTEM VALUE` mit Systemzeiten | `INSERT` und `SYSTEM VERSIONING` |
| Versionierung aussetzen, fortsetzen, entfernen, Aufbewahrung ändern | Eigentum und `SYSTEM VERSIONING` |

- Die History-Tabelle hat keine eigenen Rechte. Niemand schreibt direkt hinein, auch der Eigentümer nicht.
- `GRANT ALL` vergibt die drei neuen Rechte nicht, `REVOKE ALL` entzieht sie.
- Der Eigentümer hat anfangs nur `SELECT HISTORY`. `pg_read_all_data` liest keine alten Versionen, `pg_read_all_history` schon. Superuser dürfen alles.
- Policies (RLS) der Tabelle gelten auch für alte Versionen. Policies mit `FOR HISTORY` ersetzen sie dort.
- Nach `ERASE` gibt es keine passende Version mehr, auch nicht aus gleichzeitig laufenden Änderungen.
- `pg_history_erasure` protokolliert jede Löschung, ohne die Bedingung zu nennen.

**Hier lesen**

- `src/backend/catalog/aclchk.c`: Ableitung der Rechte von der versionierten Tabelle
- `src/backend/executor/execMain.c`: Rechteprüfung und Verbot direkter Schreibzugriffe
- `src/backend/parser/parse_history.c`: `transformHistoryStmt()`, `transformHistoryQuery()`
- `src/backend/commands/historycmds.c`: Protokoll, `PreCommit_HistoryChanges()`
- `src/backend/commands/historymaint.c`: automatisches Löschen als Eigentümer
- `src/backend/rewrite/rowsecurity.c`: `get_history_policies()`
- `src/backend/utils/misc/rls.c`, `src/backend/utils/fmgr/fmgr.c` (`SECURITY DEFINER`), `src/backend/commands/tablecmds.c` (`CheckVersioningPrivilege()`)

**Fragen**

1. Kommt jemand ohne `SELECT HISTORY` an alte Werte? Denke an Partitionen, Views, `COPY`, Fehlermeldungen, Statistik mit eigenen Operatoren, erweiterte Statistik, Trigger, `RETURNING`, Cursor, gespeicherte Pläne nach einem Rollenwechsel und logische Replikation.
2. Kommt jemand ohne `DELETE HISTORY` oder `SYSTEM VERSIONING` dazu, alte Versionen zu ändern oder zu entfernen?
3. Kann eine Version ein gleichzeitiges `ERASE` überleben?
4. Kann ein Eigentümer über Indexfunktionen, Trigger oder Standardwerte Code mit fremden Rechten ausführen lassen, etwa wenn Autovacuum oder ein Superuser die Wartung startet?
5. Wer nur `DELETE HISTORY` hat, kann `DELETE HISTORY ... BEFORE SYSTEM_TIME` ausführen und zurückrollen. Die Anzahl verrät, wie viele Versionen es gab. Gibt es ähnliche Wege, die mehr verraten?
6. Lässt sich das Protokoll ohne Superuser-Rechte ändern oder umgehen?

**Vorhandene Tests:** `history_erasure`, `history_retention`, `history_partition` in `src/test/regress/sql/`, `system-versioning-erase` in `src/test/isolation/specs/`.

**Bekannte Lücken**

- Gelöschte Werte bleiben bis zum `VACUUM` in toten Zeilen, außerdem im WAL und in Backups. `log_statement` schreibt die Bedingung mit.
- Der Eigentümer kann sich die neuen Rechte selbst geben (steht im Serverlog), alte Werte mit `ALTER COLUMN ... TYPE ... USING` ändern und die Tabelle löschen.
- `DROP COLUMN` und `DROP SYSTEM VERSIONING` mit `DROP HISTORY` stehen nicht in `pg_history_erasure`.
- Policies können Versionen vor `ERASE` verbergen, ohne Meldung.
- Tabellen mit `ON DELETE CASCADE` behalten ihre eigene History.
- Die Mindestaufbewahrung kann ein Eigentümer mit `SYSTEM VERSIONING` aufheben. `DROP DATABASE` und eingehende Replikation beachten sie nicht.
- `CREATE RULE` und `CREATE POLICY` auf einer History-Tabelle werden angenommen, haben aber keine Wirkung.

## Teil 3: Schreiben der History (P4a, P4b)

**Das muss gelten**

- Je Schlüssel gibt es zu jedem Zeitpunkt der Systemzeit, bei Perioden zu jedem Punkt beider Zeiten, höchstens eine Version. Zwischen zwei Versionen einer durchgehend vorhandenen Zeile gibt es keine Lücke, außer durch `SUSPEND`.
- In jeder Version ist `sys_start < sys_end`. Mehrere Änderungen derselben Zeile in einer Transaktion ergeben eine alte Version. Anlegen und Löschen in einer Transaktion hinterlässt keine.
- Alle Zeilen einer Transaktion tragen dieselbe Systemzeit, außer bei `TIME CONFLICT ADJUST`.
- Trägt die Zeile, ihr Schlüssel oder die Elternzeile eines Fremdschlüssels schon eine gleiche oder spätere Systemzeit aus einer anderen Transaktion, folgt 40001. Das gilt auch, wenn der Schlüssel oder das Kind inzwischen gelöscht ist.
- `AS OF t` liefert denselben Stand, den eine Abfrage damals gesehen hätte, sobald keine ältere schreibende Transaktion mehr läuft (`pg_system_time_horizon()`).
- Rollback, Savepoints, vorbereitete Transaktionen und Absturz hinterlassen Haupttabelle und History passend zueinander.
- Alle Partitionen einer Tabelle haben eine gemeinsame History. `ATTACH` übernimmt die History der neuen Partition, `DETACH` gibt ihr die alten Versionen mit, die in ihre Grenzen passen.
- `ADD COLUMN ... DEFAULT x` schreibt in alte Versionen `NULL`, nicht `x`.

**Hier lesen**

- `src/backend/executor/execVersioning.c`: der Kern, vor allem `ExecVersioningBeginChange()`, `ExecVersioningSaveOldRow()`, `ExecVersioningRowStart()`, `ExecVersioningCheckKey()`, `LatestHistoryEnd()` und `FlushHistory()`
- `src/backend/access/transam/systime.c`: Systemzeit, Horizont, vorbereitete Transaktionen
- `src/backend/executor/nodeModifyTable.c`, `execReplication.c`, `src/backend/commands/copyfrom.c`: Aufrufer
- `src/backend/utils/adt/ri_triggers.c`: Zeitkonflikte zwischen Eltern und Kindern
- `src/backend/commands/tablecmds.c` und `src/backend/catalog/pg_system_versioning.c`: Schemaänderungen, `SUSPEND`, Partitionen

**Fragen**

1. Gibt es einen Schreibweg ohne History oder mit doppelter Version? Denke an `MERGE`, `ON CONFLICT`, `ON OVERLAP`, Partitionswechsel, Kaskaden, Trigger, `COPY`, datenändernde CTEs, Savepoints und `UPDATE` ohne geänderte Werte.
2. Zeilen werden gepuffert und in `FlushHistory()` geschrieben. Können bei Fehlern, verschachtelten Befehlen, Triggern oder Funktionsaufrufen Versionen verloren gehen oder zu spät sichtbar werden?
3. Lassen sich Zeitkonflikte umgehen, etwa durch Uhr zurück, Subtransaktionen, vorbereitete Transaktionen oder `ADJUST`?
4. Ist `pg_system_time_horizon()` zu irgendeinem Zeitpunkt zu groß?
5. Können Schemaänderungen und gleichzeitige Schreiber Haupttabelle und History auseinanderbringen? Achte auf Sperren, deren Reihenfolge und Verklemmungen.
6. Verändert eine Schemaänderung alte Werte unbemerkt?

**Vorhandene Tests:** `system_versioning*` in `src/test/regress/sql/`, `system-versioning*` in `src/test/isolation/specs/`, `src/test/recovery/t/062_system_time.pl`.

**Bekannte Lücken**

- Keine Zeitkonflikte bei `EXCLUDE`-Constraints, `UNIQUE`-Indizes auf Ausdrücken oder mit Bedingung und Schlüsseln mit einer Spalte `WITHOUT SYSTEM VERSIONING`.
- `ATTACH` vergleicht die alten Versionen beider Seiten nicht. Derselbe Schlüssel kann dann für dieselbe Zeit doppelt vorkommen.
- `DROP SCHEMA ... CASCADE` mit einer einzelnen Partition lässt deren alte Versionen in der gemeinsamen History.
- `pg_system_time_horizon()` setzt voraus, dass die Uhr nicht zurückgestellt wird.
- Bewusst abgelehnt werden `TRUNCATE`, `COPY ... FREEZE`, `DROP TABLE` einer einzelnen Partition, `DETACH ... CONCURRENTLY`, `INHERITS`, typisierte Tabellen und Fremdtabellen.

## Teil 4: Dump, Upgrade und Replikation (P7)

**Das muss gelten**

- Nach `pg_dump` und Wiederherstellen liefert jede `AS OF`-Abfrage dasselbe wie vorher. Unterbrechungen durch `SUSPEND` und das Löschprotokoll kommen mit. `--no-history` lässt alte Versionen weg.
- `pg_upgrade` übernimmt Haupttabelle und History ohne Umschreiben.
- Logische Replikation überträgt standardmäßig auch die History. Der Abonnent übernimmt die Systemzeiten und schreibt keine eigene History. Auch `DELETE HISTORY`, `REDACT HISTORY` und `ERASE` kommen an.
- Mit `publish_history = false` schreibt der Abonnent eine eigene History mit eigenen Zeiten. Beim Sender warnen die Löschbefehle dann, dass Kopien bleiben können.
- `INSERT ... OVERRIDING SYSTEM VALUE` und `COPY` nehmen keine Systemzeiten in der Zukunft und keine Überschneidung beim selben Schlüssel an.
- `SET SYSTEM VERSIONING (HISTORY TABLE ...)` prüft eine übernommene Tabelle vollständig. `pg_check_versioning()` findet jede fehlerhafte Zeile.

**Hier lesen**

- `src/bin/pg_dump/pg_dump.c`: `dumpSystemVersioning()`, dazu `pg_dump_sort.c` und `common.c`
- `src/backend/commands/historycheck.c`: Prüfung der History
- `src/backend/executor/execVersioning.c`: `ExecVersioningImportOldVersion()`, `FindOverlappingRow()`, `WaitForSystemTime()`
- `src/backend/catalog/pg_publication.c` und `src/backend/replication/pgoutput/pgoutput.c`: Senden, Zeilenfilter, Spaltenlisten
- `src/backend/replication/logical/worker.c`, `relation.c`, `tablesync.c`: Empfangen

**Fragen**

1. Gibt es Tabellen, deren Dump sich nicht oder falsch wiederherstellen lässt? Denke an Partitionen, partitionierte History, gelöschte und umbenannte Spalten, andere Eigentümer, eigene Namen der Systemspalten, Policies, Trigger und Rechte.
2. Kann beim parallelen Wiederherstellen die Reihenfolge falsch sein?
3. Umgehen Zeilenfilter oder Spaltenlisten einer Publikation sich über die History? Werden alte Werte übertragen, die der Filter ausschließt?
4. Können erste Synchronisation und laufende Änderungen eine Version doppelt oder gar nicht übertragen?
5. Was geschieht bei Abbruch und Wiederaufnahme, bei zwei Publikationen mit verschiedenen Einstellungen und bei einem Zeitkonflikt beim Abonnenten?
6. Können zwei Sitzungen gleichzeitig alte Versionen einspielen, die sich überschneiden?

**Vorhandene Tests:** `src/bin/pg_dump/t/012_system_versioning.pl`, `src/bin/pg_upgrade/t/010_system_versioning.pl`, `src/test/subscription/t/039_system_versioning.pl` und `040_system_versioning_history.pl`, `system-versioning-import` in `src/test/isolation/specs/`.

**Bekannte Lücken**

- Geht die Uhr des Zielservers nach, können ganz frische Zeilen beim Wiederherstellen als „in der Zukunft“ abgelehnt werden.
- `pg_restore -t` stellt weder History noch Verbindung her. `pg_dump` einer einzelnen Partition warnt, dass alte Versionen fehlen.
- `pg_restore` kennt `--no-history` nicht. `pg_restore --clean` scheitert bei Partitionen auch ohne Versionierung an geerbten Primärschlüsseln.
- Sind nur einzelne Partitionen veröffentlicht, geht deren History nicht mit.
- Unterbrechungen durch `SUSPEND` und das Löschprotokoll werden nicht repliziert.
- Der Abonnent braucht eine gleichnamige History-Tabelle, sonst bricht die Replikation mit einem Fehler ab.
- Versionierte Tabellen von Servern mit einem Zwischenstand der Pakete P4a bis P6 lassen sich nicht sichern.

## Teil 5: Fristen und Partitionen der History (P9)

**Das muss gelten**

- `HISTORY PARTITION BY SYSTEM_TIME INTERVAL '1 year'` legt die laufende und die nächsten zwei Partitionen an, dazu eine Default-Partition. Autovacuum legt weitere an, sortiert die Default-Partition um und entfernt leere alte Partitionen. Fällt es aus, gelingt trotzdem jede Änderung.
- `MINIMUM`: `DELETE HISTORY`, `REDACT HISTORY`, `ERASE`, `DROP TABLE` und `DROP COLUMN ... DROP HISTORY` schlagen fehl, wenn eine betroffene Version jünger ist. Dann wird nichts gelöscht.
- `MAXIMUM`: Autovacuum löscht abgelaufene Versionen, nie zu junge, und protokolliert das in `pg_history_erasure` mit der Art `m`. Fristen zählen ab `sys_end`, mit `ALIGN YEAR` ab Ende des Kalenderjahres in der gespeicherten Zeitzone.
- `pg_maintain_history()` tut dasselbe von Hand und verlangt `MAINTAIN`.
- Trigger `AFTER DELETE HISTORY` feuern bei `DELETE HISTORY`, `REDACT HISTORY` und `ERASE`, nicht bei der automatischen Löschung.

**Hier lesen:** `src/backend/commands/historymaint.c`, `src/backend/executor/execVersioning.c` (`ExecVersioningDeletePartitions()`, `GetHistoryTarget()`), `src/backend/postmaster/autovacuum.c`, `src/backend/commands/tablecmds.c`.

**Fragen**

1. Kann eine Version verloren gehen oder doppelt entstehen, während die Wartung Zeilen aus der Default-Partition verschiebt und andere Sitzungen schreiben?
2. Kann das Leeren oder Entfernen einer ganzen Partition Versionen treffen, die gleichzeitig hinzukommen oder noch geschützt sind?
3. Sind die Grenzen richtig bei Schaltjahren, Zeitumstellung, Monatsenden und anderer `TimeZone` der Sitzung?
4. Drohen Verklemmungen zwischen Wartung, Schreibern, `ALTER TABLE` und `ERASE`?

**Vorhandene Tests:** `history_partition`, `history_retention` in `src/test/regress/sql/`, `system-versioning-maintenance` in `src/test/isolation/specs/`, `src/test/modules/test_misc/t/019_history_maintenance.pl`.

**Bekannte Lücken**

- Die Mindestfrist ist umgehbar, siehe Teil 2.
- Ganze Partitionen werden nur in `READ COMMITTED` geleert, nicht bei replizierter History oder aktiver RLS. Ältere Snapshots sehen die Partition danach leer, wie bei `TRUNCATE`.
- `oldest_version` in `pg_stat_history` ist eine Schätzung.
- Autovacuum wartet nur eine Sekunde auf Sperren. Tabellen mit dauernd offenen Transaktionen bleiben länger liegen.
- Eine vorhandene History lässt sich nicht mit einem Befehl partitionieren.

## Teil 6: Perioden und Constraints (P2, P3)

**Das muss gelten**

- `PERIOD FOR v (f, t)` legt eine unsichtbare, gespeicherte Range-Spalte `v` an. Beginn und Ende sind `NOT NULL`, ein `CHECK` erzwingt Beginn vor Ende. Erlaubt sind `date`, `timestamp` und `timestamptz`. Je Tabelle gibt es höchstens eine fachliche Periode.
- Unsichtbare Spalten (`INVISIBLE`) fehlen in `SELECT *`, sind aber mit Namen nutzbar.
- Schlüssel mit `WITHOUT OVERLAPS` auf einer `PERIOD` prüfen am Ende des Befehls. Ein Befehl darf alle Nachbarn gemeinsam verschieben. Schlüssel auf gewöhnlichen Range-Spalten prüfen weiter je Zeile.
- Fremdschlüssel mit `PERIOD`: Die Elternzeilen decken zusammen den ganzen Zeitraum des Kindes ab. `CASCADE` beim Löschen, `SET NULL` und `SET DEFAULT` wirken nur auf den Teil, der bei den Eltern wegfällt.
- `ON UPDATE CASCADE` ändert den Schlüssel der Kinder, nie deren Zeitraum. Fehlt danach ein benötigter Teil, folgt `23503`.
- `RESTRICT` schlägt nur fehl, wenn ein benutzter Zeitpunkt wegfällt (`23001`).
- `WITHOUT GAPS` prüft am Ende der Transaktion, Fehler `23514`.

**Hier lesen:** `src/backend/catalog/pg_period.c`, `src/backend/parser/parse_utilcmd.c`, `src/backend/commands/tablecmds.c`, `src/backend/executor/execIndexing.c`, `src/backend/commands/constraint.c`, `src/backend/utils/adt/ri_triggers.c`.

**Fragen**

1. Lässt sich ein Zustand festschreiben, der einen Schlüssel, einen Fremdschlüssel oder `WITHOUT GAPS` verletzt? Denke an gleichzeitige Sitzungen, Trigger, Savepoints, `ON CONFLICT`, `COPY`, Partitionen und `SET CONSTRAINTS`.
2. Wird die Prüfung am Befehlsende in jedem Weg wirklich ausgeführt, auch bei verschachtelten Befehlen und Fehlern?
3. Wirken die Fremdschlüsselaktionen richtig bei mehreren Elternzeilen, mehreren Ebenen und Selbstbezug?
4. Bleiben Range-Spalte, Beginn und Ende immer passend zueinander?
5. Stört eine unsichtbare Spalte vorhandene Funktionen, etwa Zeilentypen, Views, `INSERT` ohne Spaltenliste, `COPY` oder `CREATE TABLE AS`?

**Vorhandene Tests:** `period`, `period_constraint`, `period_portion`, `invisible_column`, `without_overlaps` in `src/test/regress/sql/`, `period-constraint` in `src/test/isolation/specs/`.

**Bekannte Lücken**

- Übernimmt im selben Befehl eine andere Elternzeile den alten Schlüssel, kommt der Fehler `27000`.
- Bei `WITHOUT GAPS` können sich zwei Transaktionen gegenseitig blockieren, eine endet mit `40P01`.
- Bei abgeschalteten Triggern prüft der Schlüssel je Zeile, und `WITHOUT GAPS` prüft nicht.
- Logische Replikation prüft Schlüssel auf einer `PERIOD` beim Empfänger je Zeile. Ist der Schlüssel dort `DEFERRABLE`, wird gar nicht geprüft.
- `ADD PERIOD` ohne `NOT VALID` schreibt die Tabelle neu und sperrt sie so lange.
- `SELECT *` in SQL-Funktionen, die den Zeilentyp liefern, passt nicht zu Tabellen mit unsichtbaren Spalten.

## Teil 7: Zeitabschnitte ändern und einpassen (P1a, P1c, P1d)

**Das muss gelten**

- `FOR PORTION OF` ändert nur innerhalb des Abschnitts. Alles außerhalb behält Wert und Zeitraum. Lücken werden nicht gefüllt.
- Grenzen werden einmal je Befehl ausgewertet, `EXPLAIN` ohne `ANALYZE` führt keine Nutzerfunktionen aus.
- Die Zeilenzahl zählt getroffene Zeilen, `RETURNING` liefert keine Reste.
- Trigger der Reste laufen am Ende des Befehls, `INSERT`-Statement-Trigger einmal je Befehl auf der genannten Tabelle. Verwirft ein `BEFORE INSERT`-Trigger einen Rest, folgt der Fehler `27000`.
- Trifft `UPDATE FOR PORTION OF` mehrere Quellzeilen für dieselbe Zeile, folgt `21000`.
- `UNTIL CHANGED` endet mit der Zeile, die den Startpunkt enthält.
- `INSERT ... ON OVERLAP`: `ERROR` meldet `23P01`. Bei `REPLACE` gewinnt der neue Satz, vorhandene Zeilen werden geschnitten. Bei `FILL` gewinnt der Bestand, der neue Satz füllt nur Lücken. `REPLACE` verlangt zusätzlich das Recht `DELETE`.
- Maßgeblich ist der Primärschlüssel mit `WITHOUT OVERLAPS`, sonst der einzige solche `UNIQUE`-Constraint, sonst Fehler `42P10`.

**Hier lesen:** `src/backend/parser/analyze.c`, `src/backend/parser/gram.y`, `src/backend/rewrite/rewriteHandler.c`, `src/backend/executor/nodeModifyTable.c`, `src/backend/utils/adt/ruleutils.c`.

**Fragen**

1. Gibt es eine Lage von Zeile und Abschnitt mit falschem Ergebnis? Denke an gleiche Grenzen, `infinity`, unbegrenzte Ranges, leere Ranges, `NULL` und Multiranges.
2. Werden Rechte, RLS, `WITH CHECK OPTION`, `CHECK` und generierte Spalten auch für Reste richtig geprüft und berechnet?
3. Stimmen Ergebnis und Trigger bei Vererbung, Partitionen, Views, CTEs, vorbereiteten Anweisungen und PL/pgSQL?
4. Geben `pg_get_viewdef()` und `pg_get_ruledef()` neue Syntax so aus, dass sie wieder dasselbe bedeutet?
5. Verändert die neue Grammatik die Bedeutung von vorhandenem SQL?

**Vorhandene Tests:** `for_portion_of`, `on_overlap`, `period_fuzz` in `src/test/regress/sql/`.

**Bekannte Lücken**

- Eine `DO INSTEAD`-Regel auf einer Tabelle, die auf eine andere Tabelle umleitet, ändert dort ganze Zeilen.
- Hat ein `WITH`-Teil desselben Befehls die Zeile schon geändert, ignoriert `UPDATE` sie, wie in PostgreSQL üblich.
- Bei Grenzen wie `CURRENT_DATE` nutzt der Planer einen Standardwert zur Schätzung.
- Gleichzeitigkeit gehört zu Teil 1.

## Teil 8: Zeitreisen (P5)

**Das muss gelten**

| Klausel hinter dem Tabellennamen | Trifft eine Zeile, wenn |
| --- | --- |
| `FOR SYSTEM_TIME AS OF t` | `sys_start <= t AND sys_end > t` |
| `FOR SYSTEM_TIME FROM a TO b` | `sys_start < b AND sys_end > a`, nur wenn `a < b` |
| `FOR SYSTEM_TIME BETWEEN a AND b` | `sys_start <= b AND sys_end > a`, nur wenn `a <= b` |
| `FOR SYSTEM_TIME CONTAINED IN (a, b)` | `sys_start >= a AND sys_end <= b` |
| `FOR SYSTEM_TIME ALL` | immer |
| `FOR v ...` mit dem Namen einer Periode oder Range-Spalte | dieselben Regeln auf deren Beginn und Ende |
| `FOR PORTION OF v FROM a TO b` | wie `FROM a TO b`, der Zeitraum wird auf das Fenster gekürzt |

- Die Klauseln sind kombinierbar, die Reihenfolge ist egal. An einer View wirken sie auf alle passenden Tabellen darin. Eine Klausel in der View selbst hat Vorrang.
- `AS OF` mit einer Systemzeit in der Zukunft ist ein Fehler.
- `default_system_time` wirkt auf alle versionierten Tabellen ohne eigene Klausel, auch in Views und Funktionen (Ausnahme: `SECURITY DEFINER`, siehe Teil 2). Änderungen an versionierten Tabellen sind solange gesperrt. Fremdschlüssel, `REFRESH`, Indexaufbau, Replikation und `pg_dump` sehen den heutigen Stand.
- `default_valid_time` wirkt nur beim Lesen.
- War die Versionierung zum gefragten Zeitpunkt oder danach ausgesetzt, kommt die Warnung `history of table "..." is incomplete`.

**Hier lesen:** `src/backend/rewrite/rewritePeriod.c`, `src/backend/utils/adt/periodfuncs.c`, `src/backend/parser/parse_clause.c`, `src/backend/optimizer/util/clauses.c`, `src/backend/optimizer/path/clausesel.c`.

**Fragen**

1. Liefert eine Abfrage zu viele, zu wenige oder doppelte Zeilen? Denke an Outer Joins, Unterabfragen, `LATERAL`, CTEs, Views in Views, Partitionen und gelöschte Spalten.
2. Verwenden gespeicherte Pläne nach Änderung der Einstellungen oder Parameter alte Zeiten?
3. Gibt es einen Schreibweg, der trotz gesetztem `default_system_time` durchgeht oder alte Werte in aktuelle Zeilen schreibt?
4. Sieht ein interner Ablauf wie eine Constraintprüfung versehentlich den alten Stand?

**Vorhandene Tests:** `period_select`, `period_time_travel` in `src/test/regress/sql/`, `period-select` in `src/test/isolation/specs/`.

**Bekannte Lücken**

- `NULL` als Zeit ist ein Fehler, außer bei `FOR PORTION OF`, dort heißt es unbegrenzt. Flüchtige Funktionen und Unterabfragen sind als Zeitangabe nicht erlaubt.
- `FOR SYSTEM_TIME ALL` warnt nicht vor Unterbrechungen.
- Nicht möglich mit Systemzeit: `TABLESAMPLE`, `ONLY` auf partitionierten Tabellen, `FOR UPDATE`.
- Bei Joins fehlen dem Planer Spaltenstatistiken. Pläne werden bei jeder Änderung der Einstellungen neu erstellt.

## Teil 9: Temporale Joins und Aggregation (P8)

**Das muss gelten**

Maßstab ist der Vergleich Zeitpunkt für Zeitpunkt: Das Ergebnis stimmt genau dann, wenn es an jedem Zeitpunkt dasselbe liefert wie die gewöhnliche Abfrage auf den Zeilen, die dann gelten.

- `a [LEFT | RIGHT | FULL] JOIN b ON ... OVERLAPPING PERIOD (a.vt, b.vt) AS vt`: Schnittmenge der Zeiträume, bei Outer Joins dazu die nicht abgedeckten Stücke mit `NULL`.
- `LEFT SEMI JOIN` liefert die abgedeckten Stücke der linken Zeile, `LEFT ANTI JOIN` die nicht abgedeckten.
- `GROUP BY k, OVERLAPPING PERIOD vt AS p`: ein neuer Abschnitt an jeder Grenze. Ohne weitere Gruppierung erscheinen auch Abschnitte mit `count = 0`, aber nur zwischen erster und letzter Grenze.
- Doppelte Zeilen zählen mehrfach. Rechte und RLS gelten wie sonst.

**Hier lesen:** `src/backend/rewrite/rewriteOverlapping.c`, `src/backend/parser/parse_clause.c`, `src/backend/utils/adt/ruleutils.c`.

**Fragen**

1. Weicht ein Ergebnis vom Vergleich Zeitpunkt für Zeitpunkt ab? Schreibe dafür einen Zufallstest mit kleinen Tabellen, Duplikaten, `NULL` im Schlüssel, `infinity` und mehreren hintereinander gesetzten Joins.
2. Stimmen Aggregate mit `DISTINCT`, `FILTER`, `HAVING`, `ORDER BY` und Fensterfunktionen?
3. Bleibt die Bedeutung in Views, nach Dump und in Kombination mit `FOR SYSTEM_TIME` erhalten?
4. Bricht der Umbau der Abfrage bei Ganzzeilenverweisen, `USING`, Unterabfragen in der Join-Bedingung oder CTEs?

**Vorhandene Tests:** `overlapping_period` in `src/test/regress/sql/`.

**Bekannte Lücken**

- Zeilen mit leerem Zeitraum oder `NULL` fehlen im Ergebnis, auch beim Outer Join.
- Benachbarte Abschnitte mit gleichem Ergebnis werden nicht zusammengefasst.
- Nicht möglich: Grouping Sets, Multiranges, `NATURAL`, Join-Bedingungen mit flüchtigen Funktionen, Zeilensperren auf der mit `NULL` aufgefüllten Seite, temporale Mengenoperationen.
- Outer, Semi und Anti-Joins sind ohne Index auf den Join-Spalten langsam.

## So berichtest du

Diese Form gilt für jeden Teilbericht und den Gesamtbericht. Nummeriere Befunde nach Teil, zum Beispiel B3.2. Beginne mit einer Zeile Urteil (keine Befunde, Befunde ohne Datenverlust, Befunde mit Datenverlust oder Rechteproblem). Dann der geprüfte Commit und ob du gebaut und getestet hast. Danach die Befunde, die schwersten zuerst:

```
### B<Teil>.<Nummer>: <ein Satz, was falsch ist>
- Schwere: kritisch | hoch | mittel | niedrig
- Stelle: <Datei:Zeile, Funktion>
- Nachweis: ausgeführt | nur gelesen
- Ablauf: <SQL oder Spec-Datei, alle Sitzungen, vollständig>
- Erwartet: <Ergebnis nach den Regeln oben>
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

Schließe mit einer kurzen Antwort auf jede Frage des Teils und einer Liste dessen, was du nicht geprüft hast. Die letzte Zeile eines Teilberichts lautet `Teil abgeschlossen`.
