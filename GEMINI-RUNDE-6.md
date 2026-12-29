# Prüfauftrag, Runde 6: Die ganze bitemporale Erweiterung für PostgreSQL 19

> **Nur zum Nachschlagen.** Dieser Auftrag ist abgeschlossen. Der aktuelle Auftrag steht in `GEMINI.md`. Von hier gelten nur noch die Regeln unter „Das muss gelten“ und der Abschnitt „Bekannt“.

Du prüfst fremden Code. Du suchst Fehler und meldest sie. Du änderst nichts.

Dieser Branch enthält PostgreSQL 19 mit einer Erweiterung im Kern: Gültigkeitszeiten (`PERIOD FOR`, `FOR PORTION OF`), Systemversionierung mit History-Tabellen, Zeitreisen, eigene Rechte für alte Versionen und deren Löschung. Ein KI-Modell hat den Code geschrieben. In fünf Runden hast du Teile davon geprüft, zuletzt den Stand `6c43616a`. Deine bestätigten Befunde sind behoben.

Diese Runde gilt wieder der ganzen Erweiterung. Drei Dinge hat noch niemand unabhängig geprüft: die Korrekturen aus Runde 5, die neue Funktion „Benutzer und Art der Änderung“ und das Verhalten bei gleichzeitigen Schemaänderungen. Damit beginnst du.

| Aufgabe | Inhalt |
| --- | --- |
| 1 | Korrekturen aus Runde 5 |
| 2 | Benutzer und Art der Änderung |
| 3 | Gleichzeitige Schemaänderungen (Schwerpunkt) |
| 4 | Die ganze Erweiterung, neun Teile |
| 5 | Zusammenspiel der Teile |
| 6 | Zufallstest und Last |

## Regeln für dich

1. **Nur Befunde.** Ändere keine vorhandene Datei, committe nichts, öffne keinen Pull Request und kein Issue. Schreiben darfst du nur in den Ordner `befunde/runde-6/` im Checkout, in den Installationsordner `$HOME/pg-review6` und nach `/tmp`. Dateien, die beim Bauen und Testen entstehen, sind erlaubt.
2. **Ein einziger Bericht.** Er heißt `befunde/runde-6/bericht.md`. Ergänze ihn nach jeder Aufgabe und nach jedem der neun Teile, damit nichts verloren geht. Gib ihn am Ende auch als Antwort aus.
3. **Ohne Rückfragen.** Bearbeite die Aufgaben in der Reihenfolge der Tabelle. Liegt schon ein angefangener Bericht vor, mache dort weiter. Reicht eine Sitzung nicht, nenne die letzte fertige Aufgabe. Kürze keine, nur um alle zu schaffen.
4. **Belege statt Vermutungen.** Jeder Befund nennt Datei und Zeile und den Weg, auf dem der Fehler eintritt. Führe wenn möglich einen Testfall aus und schreibe, ob du ihn ausgeführt oder den Code nur gelesen hast.
5. **Glaube den Kommentaren im Code nicht.** Sie stammen vom selben Modell wie der Code. Prüfe, ob ihre Begründungen stimmen.
6. **Findest du keinen Fehler, schreibe das.** Das ist ein gutes Ergebnis. Nenne, was du geprüft hast. Erfinde nichts. Stil und Benennung interessieren nicht.
7. **Vergleiche mit unverändertem PostgreSQL,** bevor du etwas meldest, das auch ohne die Erweiterung vorkommen kann. Den unveränderten Code zeigt `git show ca30c04b:<Datei>`.
8. **Beende nur Server und Prozesse, die du selbst gestartet hast**, immer über deren Datenverzeichnis oder Prozessnummer.
9. Berichte früherer Runden in `befunde/` darfst du lesen und nutzen, aber nicht ändern.

## Der Stand

Geprüft wird `8bccfb8d`. Dieser Branch enthält genau diesen Code und dazu nur die Aufträge. Kontrolliere das zuerst:

```bash
git merge-base --is-ancestor 8bccfb8d HEAD && git diff --stat 8bccfb8d HEAD
```

Erwartet: genau `GEMINI.md` und `GEMINI-RUNDE-1.md` bis `GEMINI-RUNDE-5.md`. Kommt ein Fehler oder mehr, führe `git pull --ff-only` aus. Hilft das nicht, brich ab und melde es.

Die Basis ist der PostgreSQL-Commit `ca30c04b`. `git diff ca30c04b 8bccfb8d` zeigt die ganze Erweiterung, `git diff 6c43616a 8bccfb8d` alles seit Runde 5. Die Dokumentation liegt in `doc/src/sgml/`. Widersprechen sich Code und Dokumentation, ist das ein Befund.

## Bauen

Nötig sind ein C-Compiler, `make`, `bison`, `flex`, `perl` und für die TAP-Tests das Perl-Modul `IPC::Run`. PostgreSQL läuft nicht als `root`, nimm einen normalen Benutzer.

```bash
git clone --depth 200 --branch bitemporal/review-gemini-6 https://github.com/rpx99/postgres bitemporal-review-6
cd bitemporal-review-6
export INST="$HOME/pg-review6"
./configure --prefix="$INST" --enable-cassert --enable-debug \
    --enable-tap-tests --enable-injection-points --without-icu --without-readline
make -s -j"$(nproc)" world-bin && make -s install-world-bin
mkdir -p befunde/runde-6
"$INST/bin/initdb" -A trust -D /tmp/review6
"$INST/bin/pg_ctl" -w -D /tmp/review6 -o "-p 5586 -k /tmp -c listen_addresses=" -l /tmp/review6.log start
```

Kannst du nicht bauen, lies nur und sage das am Anfang des Berichts.

Eigene Abläufe mit mehreren Sitzungen:

```bash
src/test/isolation/isolationtester "host=/tmp port=5586 dbname=postgres" < befunde/runde-6/probe.spec
```

Beispiel für `probe.spec`. Eine Sitzung hängt eine Partition an, während eine andere auf eine Zeile wartet:

```
setup
{
  CREATE TABLE p (id int NOT NULL, f date, t date, x int, PERIOD FOR v (f, t)) PARTITION BY RANGE (id);
  CREATE TABLE p1 PARTITION OF p FOR VALUES FROM (0) TO (100);
  CREATE TABLE p2 (LIKE p INCLUDING ALL);
  INSERT INTO p VALUES (1, '2026-01-01', '2027-01-01', 0);
}
teardown { DROP TABLE p; }

session s1
step b1 { BEGIN; }
step u1 { UPDATE p SET x = 1; }
step a1 { ALTER TABLE p ATTACH PARTITION p2 FOR VALUES FROM (100) TO (200); }
step c1 { COMMIT; }

session s2
step u2 { UPDATE p SET x = x + 10; }
step q2 { SELECT id, f, t, x FROM p ORDER BY id; }

permutation b1 u1 a1 u2 c1 q2
```

Die vorhandenen Tests bestehen beim Entwickler. Wiederhole sie nicht nur, sondern suche Fälle, die ihnen fehlen:

```bash
make -C src/test/regress check
make -C src/test/isolation check
```

## Aufgabe 1: Korrekturen aus Runde 5

Lies `git show 053f2233 bd44de43 03c1957a`. Führe deine Abläufe R5-1 bis R5-9 noch einmal aus. Prüfe für jede Korrektur drei Dinge: Ist sie vollständig? Gibt es dasselbe Muster an anderer Stelle? Schafft sie einen neuen Fehler?

Besondere Fragen:

1. **Partitionen und Neustart:** `ExecCheckRestartPlan` in `execMain.c` vergleicht die Partitionen des Plans (`PlannedStmt.inheritanceSets`) mit den heutigen und meldet sonst `40001`. Fehlt dort je eine Tabelle, etwa in Unterabfragen, Views, CTEs, Policies, bei weggelassenen Partitionen, mehreren Ebenen, klassischer Vererbung oder gespeicherten Plänen? Welche anderen Schemaänderungen machen einen Plan beim Neustart ungültig?
2. **Eigene Zeilen in der Suche:** `ExecInitOverlapSearch` und `postponed_last_cid` in `execIndexing.c` entscheiden, wann eine Suche nicht früh enden darf. Stimmt das bei Cursorn, Funktionen in Abfragen, Triggern, Parallelarbeitern und Savepoints?
3. **Ausstehende Prüfungen:** Die Liste der Zeilen wird bei Rollback eines Savepoints aufgeräumt (`AtEOSubXact_OverlapChecks`). Bleibt ein Eintrag zu viel oder fehlt einer?
4. **Systemzeit:** `XactSystemTimeTold` in `systime.c` und `ExecLockBeforeAdjust` in `nodeModifyTable.c`. Kann eine schon genannte oder gespeicherte Systemzeit noch geändert werden? Bleibt nach einem Fehler oder `DO NOTHING` ein falscher Zustand zurück?
5. **Planer:** `overlap_clause_is_better` in `indxpath.c`. Kann ein Plan falsche Zeilen liefern oder viel langsamer sein als vorher?

## Aufgabe 2: Benutzer und Art der Änderung

Diese Funktion ist neu: `git show 0ca5cc1e 5083c3a5`. Die Beschreibung für Anwender steht in `ddl.sgml` unter „Recording Who Made a Change“.

```sql
CREATE TABLE orders (
    order_no integer PRIMARY KEY,
    status text,
    db_user text GENERATED ALWAYS AS (SESSION_USER),
    app_user text GENERATED ALWAYS AS (CURRENT CLIENT_USERID),
    operation char(1) GENERATED ALWAYS AS (DATA CHANGE OPERATION)
) WITH SYSTEM VERSIONING (ON DELETE ADD EXTRA ROW);
```

**Das muss gelten.**

- Jede Version nennt den Benutzer und die Art der Änderung, durch die sie entstanden ist: `I` für Einfügen, `U` für Ändern. Das gilt auf jedem Schreibweg, auch bei Kaskaden, Triggern, `COPY`, `MERGE`, `ON CONFLICT` und `ON OVERLAP`.
- `app_user` kommt aus der Einstellung `client_userid`. Ist sie leer, steht dort der Sitzungsbenutzer. Setzen dürfen sie nur Superuser und Rollen mit `GRANT SET`, und nur für die laufende Transaktion. Danach ist sie wieder leer.
- `db_user` ist die angemeldete Rolle. Sie lässt sich nur als Superuser ändern.
- Mit `ON DELETE ADD EXTRA ROW` entsteht für jede gelöschte Zeile genau eine zusätzliche History-Zeile mit `D`, den letzten Werten und dem Benutzer, der gelöscht hat. Ihr `sys_start` und `sys_end` sind gleich, deshalb zeigt `AS OF` sie nie.
- Keine Zusatzzeile entsteht, wenn dieselbe Transaktion die Zeile eingefügt hat, wenn ein Teil der Zeile bleibt (`FOR PORTION OF`, Partitionswechsel), bei `ERASE` und während `SUSPEND`.
- Niemand schreibt selbst in diese Spalten. Ausnahme sind Superuser und Rollen, die mit `OVERRIDING SYSTEM VALUE` alte Versionen einspielen dürfen.

**Code:** `execVersioning.c` (`RecordChange`, `SaveDeletion`, `AddHistoryRow`), `nodeModifyTable.c`, `tablecmds.c` (`AddExtraRowsForDeletions`), `guc.c` (`GUC_LOCAL_ONLY`), `historycheck.c`, `pg_publication.c`, `relation.c`, `pg_dump.c`. Tests: `history_user.sql`, `system-versioning-user.spec`.

Fragen:

1. **Genau eine Zusatzzeile:** Stimmt das beim Neustart eines Befehls, bei `TIME CONFLICT ADJUST`, `FOR PORTION OF`, `ON OVERLAP REPLACE`, `MERGE`, Partitionswechsel, Kaskaden, Savepoints und wenn eine Zeile in einer Transaktion gelöscht und neu eingefügt wird?
2. **Fälschen:** Kann jemand ohne Recht einen anderen Namen eintragen, oder bleibt ein Name für den nächsten Benutzer einer Verbindung stehen? Denke an `set_config`, `SET` an Funktionen, `ALTER ROLE` und `ALTER DATABASE ... SET`, Verbindungsoptionen, `RESET`, `DISCARD ALL`, Savepoints, vorbereitete Transaktionen, Parallelarbeiter, Trigger, `SECURITY DEFINER` und Fremdserver.
3. **Falscher Wert:** Kann eine Version einen veralteten Benutzer oder `U` statt `I` tragen? Denke an `BEFORE`-Trigger, die die Spalten setzen, an Restzeilen, an Indizes, `CHECK` und Policies auf diesen Spalten und an andere generierte Spalten.
4. **Schlüssel der History:** Mit der Option ist der Index nicht mehr eindeutig, und die `REPLICA IDENTITY` ist `FULL`. Verlässt sich noch Code auf Eindeutigkeit? Denke an Replikation mit gleichem `sys_end`, `ERASE`, `REDACT HISTORY`, Wartung, Zeitkonflikte und Fremdschlüssel.
5. **Schemaänderung:** Was geschieht bei `ATTACH` und `DETACH` zwischen Tabellen mit und ohne die Option, beim nachträglichen Einschalten unter Last, beim Entfernen oder Umbenennen der Spalten und bei `LIKE`?
6. **Dump und Einspielen:** Bleiben Benutzer, Art und Zusatzzeilen bei `pg_dump`, `pg_upgrade`, `COPY` und `INSERT ... OVERRIDING SYSTEM VALUE` erhalten? Erkennt `pg_check_versioning()` falsche Zusatzzeilen?
7. **Rechte:** Zeigen die Zusatzzeilen jemandem ohne `SELECT HISTORY` etwas, auch über Policies?

## Aufgabe 3: Gleichzeitige Schemaänderungen

Das ist der Schwerpunkt. In Runde 5 hast du hier den schwersten Fehler gefunden. Gesucht sind seltene Kombinationen, die die Tests des Entwicklers nicht enthalten.

**Das muss gelten.** Läuft eine Schemaänderung gleichzeitig mit Lesern und Schreibern, dann ist das Ergebnis dasselbe, als wären sie nacheinander gelaufen, oder ein Befehl endet mit einem Fehler. Nie gehen Zeilen, alte Versionen oder Änderungen still verloren, nie überlappen Zeilen in einem Schlüssel, und nie stürzt der Server ab.

Kombiniere jede Zeile der linken Spalte mit jeder der rechten, soweit es Sinn ergibt. Halte dabei Transaktionen offen, auch über Savepoints, und lasse beide Seiten einmal zuerst beginnen. Die Schemaänderung kann warten, während der Befehl läuft. Sie kann festschreiben, während der Befehl auf eine Zeile wartet. Oder sie steht in derselben Transaktion vor oder nach ihm.

| Schemaänderung | Laufender Befehl |
| --- | --- |
| `ATTACH PARTITION`, `DETACH PARTITION`, `DETACH ... CONCURRENTLY`, `INHERIT`, `NO INHERIT` | `UPDATE`, `DELETE`, `MERGE` mit und ohne `FOR PORTION OF` |
| `ADD PERIOD`, `DROP PERIOD`, Schlüssel und Fremdschlüssel hinzufügen, entfernen, `VALIDATE` | `INSERT` mit `ON OVERLAP` und `ON CONFLICT`, `COPY` |
| `ADD SYSTEM VERSIONING`, `DROP`, `SUSPEND`, `RESUME`, Aufbewahrung und `TIME CONFLICT` ändern | Neustart eines Befehls in `READ COMMITTED` |
| Spalten hinzufügen, entfernen, umbenennen, Typ ändern, auch mit umgeschriebener Tabelle | offene Cursor, vorbereitete Befehle, PL/pgSQL mit gespeicherten Plänen |
| `CREATE INDEX CONCURRENTLY`, `REINDEX CONCURRENTLY`, `CLUSTER`, `VACUUM FULL`, `REPACK` | aufgeschobene Constraints, `SET CONSTRAINTS`, `WITHOUT GAPS` |
| Trigger, Regeln und Policies anlegen, ändern, abschalten | `ERASE`, `DELETE HISTORY`, `REDACT HISTORY`, `pg_maintain_history()`, Autovacuum |
| Rechte entziehen, Eigentümer wechseln, Tabelle oder Schema umbenennen | Zeitreisen in `READ COMMITTED` und `REPEATABLE READ` |
| Partitionen der History durch die Wartung | logische Replikation, `pg_dump` während der Änderung |

Fragen:

1. **Alte Annahmen:** Wo merkt sich der Code etwas über eine Tabelle, das eine andere Sitzung ändern kann, bevor er es benutzt? Denke an `ResultRelInfo`, zwischengespeicherte Pläne, den Relcache, Puffer für die History, die Liste ausstehender Prüfungen und Abfragen von `ri_triggers.c`.
2. **Sperren:** Welche Sperre hält jeder Weg auf Haupttabelle, Partitionen und History-Tabelle? Reicht sie gegen jede Schemaänderung der Tabelle oben? Prüfe auch die Stellen, die eine Tabelle nur über ihre Nummer öffnen.
3. **Verklemmungen:** Gibt es zwei Wege, die Haupttabelle und History in verschiedener Reihenfolge sperren?
4. **Abbruch:** Was bleibt zurück, wenn die Schemaänderung oder der wartende Befehl abgebrochen oder auf einen Savepoint zurückgerollt wird?
5. **Kataloge:** Passen `pg_period`, `pg_system_versioning`, Abhängigkeiten und die Struktur der History danach noch zusammen? Prüfe mit `pg_check_versioning()` und mit `pg_dump` und Wiederherstellen.
6. **Schemaänderung aus dem Befehl heraus:** Was geschieht, wenn ein Trigger oder eine Funktion die Tabelle ändert, auf der der äußere Befehl gerade arbeitet? Vorgesehen ist eine Fehlermeldung.

## Aufgabe 4: Die ganze Erweiterung

Gehe die neun Teile in `GEMINI-RUNDE-1.md` in ihrer Reihenfolge durch, dort ab „Teil 1“. Dort stehen für jeden Teil die Regeln, die Stellen im Code, Fragen und vorhandene Tests. Geprüft wird immer der heutige Stand, nicht der damalige.

Du kennst diese Teile aus früheren Runden. Beantworte die Fragen nicht noch einmal mit denselben Fällen. Suche gezielt, was damals nicht geprüft wurde. Lies dafür zuerst die Abschnitte „Nicht geprüft“ deiner alten Berichte, falls sie vorliegen.

**Überholt** sind in `GEMINI-RUNDE-1.md` diese Punkte:

- **Teil 1:** In `READ COMMITTED` beginnt ein Befehl nach einer gleichzeitigen Änderung neu, statt mit `40001` zu enden. Die Regeln stehen in `GEMINI-RUNDE-5.md` unter „Aufgabe 1“. Für höhere Isolationsstufen gilt weiter `40001`.
- **Teil 1 und 6:** Schlüssel auf einer `PERIOD` benutzen einen B-Baum statt GiST. Die Regeln stehen in `GEMINI-RUNDE-5.md` unter „Aufgabe 2“.
- **Teil 3:** Eine Transaktion, deren Systemzeit noch nirgends benutzt wurde, nimmt bei einem Zeitkonflikt eine neue. Mit `ADJUST` beginnt eine neue Zeile genau dann, wenn die ersetzte endet.
- **Teil 4:** Das neue `pg_dump` kann Server mit einem älteren Zwischenstand der Erweiterung nicht sichern.
- **Commits und Bereiche** in der Tabelle „Der Stand“ zeigen nur, was ursprünglich zu welchem Teil gehörte.

Schreibe zu jedem Teil in den Bericht: was du neu geprüft hast, die Befunde und was offen blieb.

## Aufgabe 5: Zusammenspiel

Führe mindestens diese Fälle aus, möglichst mit mehreren Sitzungen:

1. Partitionierte, versionierte Tabelle mit Periode, Fremdschlüssel mit `PERIOD`, RLS und Triggern: `FOR PORTION OF` und `MERGE` verschieben Zeilen in eine andere Partition, während eine andere Sitzung `ERASE` ausführt.
2. `ON OVERLAP REPLACE` und `FILL` in PL/pgSQL mit `EXCEPTION`-Block, sodass Savepoints abbrechen, mit aufgeschobenem Schlüssel und `WITHOUT GAPS`.
3. Vorbereitete Transaktionen (`PREPARE TRANSACTION`), die Zeilen mit Periode und History ändern, dazu Absturz (`pg_ctl stop -m immediate`) und Neustart des Servers.
4. Logische Replikation in beide Einstellungen von `publish_history`, während der Sender `ERASE`, Schemaänderungen und Wartung ausführt.
5. Hot Standby: Zeitreisen und Abfragen über den Schlüssel, während der Primärserver ändert, `VACUUM` und `REINDEX` ausführt.
6. `pg_dump`, Wiederherstellen und `pg_upgrade` einer Datenbank, die alles davon enthält. Danach liefert jede `AS OF`-Abfrage dasselbe wie vorher.

## Aufgabe 6: Zufallstest und Last

1. **Eigener Zufallstest.** Schreibe ein Programm mit mehreren Sitzungen, die auf wenigen Schlüsseln zufällig `INSERT`, `ON OVERLAP`, `UPDATE`, `DELETE` und `MERGE` ausführen, mit und ohne `FOR PORTION OF`, dazu Savepoints und Rollback. **Zusätzlich führen ein oder zwei Sitzungen dauernd Schemaänderungen aus Aufgabe 3 aus.** Lasse es mit versionierten und einfachen, partitionierten und nicht partitionierten Tabellen laufen. Prüfe zwischendurch und am Ende **ohne den Schlüsselindex** (`SET enable_indexscan = off; SET enable_indexonlyscan = off; SET enable_bitmapscan = off`):
   - Keine Zeilen eines Schlüssels überlappen.
   - Keine festgeschriebene Änderung fehlt oder wirkt doppelt.
   - `pg_check_versioning()` liefert keine Zeile.
   - `AS OF` zu früheren Zeitpunkten liefert, was damals festgeschrieben war.

   Baue einen absichtlichen Fehler in deine Prüfung ein und zeige, dass sie ihn findet.
2. **Lastskript aus Runde 3.** Lücken, Überlappungen und Meldungen müssen überall 0 sein. Mit Debug-Build dauert es einige Minuten. Abbrüche mit `40001` und `40P01` sind normal.

   ```bash
   awk '/^#!\/bin\/bash/{p=1} p&&/^```/{exit} p' GEMINI-RUNDE-3.md > befunde/runde-6/last.sh
   PATH="$INST/bin:$PATH" bash befunde/runde-6/last.sh 5586
   ```

3. Suche danach in `/tmp/review6.log` nach `TRAP`, `PANIC`, `terminated by signal` und `XX000`.

## Bekannt: kein Befund

Neu seit Runde 5:

- **Funktionen und Neustart:** Funktionen und Trigger, die kein SQL ausführen, können beim Neustart zweimal laufen. Das steht in der Dokumentation.
- **Regeln:** Ein Befehl beginnt nur dann nicht neu, wenn eine Regel daraus mehrere Befehle macht.
- **Partitionen beim Neustart:** Wurden Partitionen oder Kindtabellen während des Wartens geändert, kommt `40001` statt eines Neustarts.
- **Suche nach mehreren Schlüsseln:** `id IN (...)` zusammen mit einem Zeitraum liest alle Versionen dieser Schlüssel. Temporale Joins lesen mehr Seiten als mit GiST. Das Einspielen alter Versionen (`OVERRIDING SYSTEM VALUE`, `COPY`) prüft alle aktuellen Zeilen eines Schlüssels. Die Ergebnisse stimmen.
- **`DETACH PARTITION ... CONCURRENTLY`** ist bei versionierten Tabellen nicht möglich.

Zu Benutzer und Art der Änderung:

- Wer `client_userid` setzen darf, kann jeden Namen angeben. Dafür gibt es daneben `SESSION_USER`.
- Einfügen und Ändern in einer Transaktion ergibt `I`. Restzeilen und Zeilen, die die Partition wechseln, tragen `U`.
- Die Option lässt sich nur mit der ganzen Versionierung wieder entfernen.
- Unterdrückt ein `BEFORE INSERT`-Trigger eine Restzeile oder eine verschobene Zeile, entsteht keine Zusatzzeile.
- Bei der Replikation brauchen beide Seiten dieselbe Option.
- Der Eigentümer der Tabelle kann die Spalten ändern.

Ältere Punkte: „Bekannt“ in `GEMINI-RUNDE-3.md`, `GEMINI-RUNDE-4.md` und `GEMINI-RUNDE-5.md`, „Neue bekannte Lücken“ in `GEMINI-RUNDE-2.md` und „Bekannte Lücken“ der Teile in `GEMINI-RUNDE-1.md`. Zwei davon gelten nicht mehr: „Constraints doppelt“ aus Runde 3, und in Teil 1 von Runde 1 der strenge Fehler `40001` in `READ COMMITTED`.

Melde einen dieser Punkte nur, wenn die Folgen schlimmer sind als beschrieben.

## So berichtest du

`befunde/runde-6/bericht.md` hat diesen Aufbau:

1. **Urteil** in einer Zeile: keine Befunde, Befunde ohne Datenverlust, oder Befunde mit Datenverlust oder Rechteproblem.
2. **Stand:** geprüfter Commit und ob du gebaut und getestet hast.
3. **Befunde**, die schwersten zuerst, jeweils so:

```
### R6-<Nummer>: <ein Satz, was falsch ist>
- Schwere: kritisch | hoch | mittel | niedrig
- Herkunft: Korrektur aus Runde 5 | Benutzer und Art der Änderung | älter | unklar
- Stelle: <Datei:Zeile, Funktion>
- Nachweis: ausgeführt | nur gelesen
- Ablauf: <SQL, Skript oder Spec, alle Sitzungen, vollständig im Bericht>
- Erwartet: <Ergebnis nach den Regeln>
- Tatsächlich: <Ergebnis oder Fehlermeldung>
- Ursache: <warum der Code das tut>
- Sicherheit der Aussage: hoch | mittel | niedrig
```

4. **Antworten** auf jede Frage der Aufgaben 1 bis 3, kurz, mit der gelesenen Stelle oder dem ausgeführten Ablauf. Zu Aufgabe 3 dazu die Liste der ausgeführten Kombinationen mit Ergebnis.
5. **Die neun Teile:** je Teil, was neu geprüft wurde.
6. **Zusammenspiel, Zufallstest und Last:** Ergebnisse, Zahl der Transaktionen und die Ausgabe des Lastskripts.
7. **Einsatz:** Welche Teile würdest du produktiv einsetzen, welche nicht? Höchstens fünf Sätze.
8. **Nicht geprüft:** alles, was offen blieb.

| Schwere | Bedeutung |
| --- | --- |
| kritisch | stiller Datenverlust, falsche Ergebnisse ohne Fehler, umgangene Rechte |
| hoch | Absturz, Verklemmung, Dump oder Replikation bricht im normalen Gebrauch |
| mittel | unnötiger Fehler oder falsches Verhalten in seltenen Fällen |
| niedrig | falsche Meldung, Dokumentation weicht ab |

Die letzte Zeile lautet `Bericht abgeschlossen`. Schreibe Abläufe vollständig in den Bericht, denn nur diese eine Datei wird weitergegeben.
