# Prüfauftrag, Runde 5: Bitemporale Erweiterung für PostgreSQL 19

> **Nur zum Nachschlagen.** Dieser Auftrag ist abgeschlossen. Der aktuelle Auftrag steht in `GEMINI.md`. Von hier gelten nur noch die Regeln unter „Das muss gelten“ und der Abschnitt „Bekannt“.

Du prüfst fremden Code. Du suchst Fehler und meldest sie. Du änderst nichts.

In Runde 4 hast du den Stand `1c3558d4` geprüft. Deine vier Befunde haben sich bestätigt und sind behoben. Danach kamen zwei große Änderungen dazu. Ein KI-Modell hat sie geschrieben, und noch niemand hat sie unabhängig geprüft:

1. **Neustart:** In `READ COMMITTED` beginnt ein Befehl nach einer gleichzeitigen Änderung von selbst neu, statt mit `40001` abzubrechen.
2. **B-Baum-Schlüssel:** Schlüssel mit `WITHOUT OVERLAPS` auf einer Periode benutzen einen B-Baum-Index statt GiST.

Beide entscheiden, was bei gleichzeitigen Änderungen geschieht. Ein Fehler dort bleibt leicht unbemerkt: Es fehlen Daten oder Zeiträume überlappen, ohne dass eine Meldung erscheint. Danach suchst du vor allem.

| Aufgabe | Inhalt | Commits |
| --- | --- | --- |
| 1 | Neustart eines Befehls | `7820a229`, `298688ba` |
| 2 | B-Baum-Schlüssel | `1c2e8c3a`, `5b66d8e2`, `6c43616a` |
| 3 | Systemzeit erneuern und anpassen | `762c206a`, `9a15dd16` |
| 4 | Kleinere Korrekturen | `51ffe888`, `d2d2f8bc`, `62b9909f`, `3c9d4c1b` |
| 5 | Zufallstest und Last | alle |

## Regeln für dich

1. **Nur Befunde.** Ändere keine vorhandene Datei, committe nichts, öffne keinen Pull Request und kein Issue. Schreiben darfst du nur in den Ordner `befunde/runde-5/` im Checkout, in die Installationsordner `$HOME/pg-review5` und `$HOME/pg-review5-alt` und nach `/tmp`. Dateien, die beim Bauen und Testen entstehen, sind erlaubt.
2. **Ein einziger Bericht.** Er heißt `befunde/runde-5/bericht.md`. Ergänze ihn nach jeder Aufgabe, damit nichts verloren geht. Gib ihn am Ende auch als Antwort aus.
3. **Ohne Rückfragen.** Bearbeite die Aufgaben in der Reihenfolge der Tabelle. Reicht eine Sitzung nicht, nenne die letzte fertige Aufgabe. Kürze keine, nur um alle zu schaffen.
4. **Belege statt Vermutungen.** Jeder Befund nennt Datei und Zeile und den Weg, auf dem der Fehler eintritt. Führe wenn möglich einen Testfall aus und schreibe, ob du ihn ausgeführt oder den Code nur gelesen hast.
5. **Glaube den Kommentaren im Code nicht.** Sie stammen vom selben Modell wie der Code. Prüfe, ob ihre Begründungen stimmen.
6. **Findest du keinen Fehler, schreibe das.** Das ist ein gutes Ergebnis. Nenne, was du geprüft hast. Erfinde nichts. Stil und Benennung interessieren nicht.
7. **Beende nur Server und Prozesse, die du selbst gestartet hast**, immer über deren Datenverzeichnis oder Prozessnummer.
8. Berichte früherer Runden in `befunde/` darfst du lesen und nutzen, aber nicht ändern.

## Der Stand

Geprüft wird `6c43616a`, der Endstand von `bitemporal/review-fixes`. Dieser Branch enthält genau diesen Code und dazu nur die Aufträge. Kontrolliere das zuerst:

```bash
git merge-base --is-ancestor 6c43616a HEAD && git diff --stat 6c43616a HEAD
```

Erwartet: genau `GEMINI.md` und `GEMINI-RUNDE-1.md` bis `GEMINI-RUNDE-4.md`. Kommt ein Fehler oder mehr, führe `git pull --ff-only` aus. Hilft das nicht, brich ab und melde es.

Alle Änderungen seit Runde 4 zeigt `git diff 1c3558d4 6c43616a`. Begriffe und Regeln stehen in `GEMINI-RUNDE-1.md`. Zwei Dinge darin sind überholt: die alte Regel, nach der jede gleichzeitige Änderung `40001` auslöst, und der GiST-Index für Schlüssel auf Perioden.

Der Vergleichsstand ist `298688ba`. Er hat den Neustart schon, die Schlüssel aber noch mit GiST. Für Aufgabe 2 zeigt er dir, was herauskommen muss.

## Bauen

Nötig sind ein C-Compiler, `make`, `bison`, `flex`, `perl` und für die TAP-Tests das Perl-Modul `IPC::Run`. PostgreSQL läuft nicht als `root`, nimm einen normalen Benutzer.

```bash
git clone --depth 150 --branch bitemporal/review-gemini https://github.com/rpx99/postgres bitemporal-review-gemini
cd bitemporal-review-gemini
export NEU="$HOME/pg-review5" ALT="$HOME/pg-review5-alt"
git worktree add --detach /tmp/pg-alt5 298688ba
for d in "$PWD:$NEU" "/tmp/pg-alt5:$ALT"; do
  (cd "${d%%:*}" && ./configure --prefix="${d##*:}" --enable-cassert --enable-debug \
      --enable-tap-tests --enable-injection-points --without-icu --without-readline \
    && make -s clean && make -s -j"$(nproc)" world-bin && make -s install-world-bin)
done
mkdir -p befunde/runde-5
```

Kannst du nicht bauen, lies nur und sage das am Anfang des Berichts.

Zwei Server, der neue Stand auf Port 5585, der alte auf Port 5587:

```bash
"$NEU/bin/initdb" -A trust -D /tmp/review5-neu
"$NEU/bin/pg_ctl" -w -D /tmp/review5-neu -o "-p 5585 -k /tmp -c listen_addresses=" -l /tmp/review5-neu.log start
"$ALT/bin/initdb" -A trust -D /tmp/review5-alt
"$ALT/bin/pg_ctl" -w -D /tmp/review5-alt -o "-p 5587 -k /tmp -c listen_addresses=" -l /tmp/review5-alt.log start
for p in 5585 5587; do "$NEU/bin/psql" -h /tmp -p $p -d postgres -c "CREATE EXTENSION btree_gist"; done
```

Der alte Stand braucht `btree_gist` für Schlüssel aus Nummer und Periode, der neue nicht.

Eigene Abläufe mit mehreren Sitzungen, einmal je Server:

```bash
for p in 5587 5585; do
  src/test/isolation/isolationtester "host=/tmp port=$p dbname=postgres" < befunde/runde-5/probe.spec
done
```

Vorlagen sind `statement-restart.spec` und `period-key.spec` in `src/test/isolation/specs/`. Die vorhandenen Tests bestehen beim Entwickler. Wiederhole sie nicht nur, sondern suche Fälle, die ihnen fehlen:

```bash
make -C src/test/regress check
make -C src/test/isolation check
```

## Aufgabe 1: Neustart eines Befehls

**Das muss gelten.**

- Die Regel gilt für `FOR PORTION OF`, für `ON OVERLAP REPLACE` und `FILL` und für jedes `UPDATE`, `DELETE` und `MERGE` auf Tabellen mit Periode. Alle anderen Tabellen verhalten sich wie im unveränderten PostgreSQL.
- In `READ COMMITTED` beginnt ein Befehl, der auf eine gleichzeitig geänderte Zeile trifft, mit einem neuen Snapshot von vorn. Das Ergebnis muss dasselbe sein, als wäre er erst nach der anderen Transaktion gestartet.
- Ein Neustart ist nur erlaubt, solange der Befehl noch nichts bewirkt hat. Sonst bleibt es bei `40001`: wenn er schon eine Zeile geändert hat, wenn eine Funktion oder ein Trigger schon SQL ausgeführt hat, bei änderndem `WITH`, `WHERE CURRENT OF`, Regeln, SQL-Funktionen, Aktionen von Fremdschlüsseln, `ERASE` und den Befehlen für die History, sowie immer in `REPEATABLE READ` und `SERIALIZABLE`.
- Kein Befehl meldet Erfolg, wenn er Zeilen nur wegen der gleichzeitigen Änderung übersehen hat.

**Code:** `ExecFailOnConcurrentChange` (`executor.h`), `ExecRequestRestart` und `ExecRestartFlag` (`execMain.c`), die Konfliktstellen in `nodeModifyTable.c`, `GetTupleForTrigger` (`trigger.c`), `ProcessQuery` (`pquery.c`), `_SPI_pquery` (`spi.c`).

Fragen, als Startpunkte und nicht als Grenzen:

1. **Umgangen:** Gibt es einen Weg zu einer gleichzeitig geänderten Zeile, der die Regel nicht fragt? Suche alle Stellen mit `TM_Updated`, `TM_Deleted` und `EvalPlanQual`.
2. **Doppelte Wirkung:** Was kann vor dem Neustart schon geschehen sein? Denke an Zeilen, Trigger, `RETURNING`, Zeilenzahl, `COPY`-Ausgabe, Meldungen, Sequenzen, Advisory Locks, Fremdtabellen und Funktionen, die nicht über SPI laufen.
3. **Alter Zustand:** Sieht der neu begonnene Befehl wirklich alles Neue, auch in Unterabfragen, InitPlans, Partitionen und mit Parametern? Bleiben Snapshots, Speicher oder Sperren übrig?
4. **Ende:** Kann ein Befehl unter Last endlos neu beginnen oder dabei in eine Verklemmung geraten, die es vorher nicht gab?
5. **Clients:** Stimmt alles auch mit vorbereiteten Befehlen, dem erweiterten Protokoll, Pipelines, Cursorn und mehreren Befehlen in einer Nachricht?
6. **Schemaänderung:** Was geschieht, wenn während des Wartens die Tabelle, die Periode oder eine Policy geändert wird?

## Aufgabe 2: B-Baum-Schlüssel

**Das muss gelten.**

- In einem gültigen Schlüssel überlappen sich nie zwei sichtbare Zeilen. Das gilt für jede Reihenfolge gleichzeitiger Transaktionen, für Savepoints, Rollback und aufgeschobene Prüfungen.
- Eine Zeile ohne Überlappung wird nie abgelehnt.
- Abfragen mit `&&`, `@>` und `<@` liefern mit und ohne den Index dieselben Zeilen.
- Von mehreren überlappenden Zeilen darf die Fehlermeldung eine andere nennen als mit GiST. Sonst gibt es keinen Unterschied zum alten Stand.

**So arbeitet der Code.** Der Index sortiert nach den übrigen Schlüsselspalten und dann nach dem Beginn des Zeitraums. Die Suche beginnt bei der letzten Zeile, die vor dem Ende des neuen Zeitraums anfängt, und geht rückwärts. Sie endet bei der ersten Zeile, die ganz vor dem neuen Zeitraum liegt. Das ist nur richtig, wenn sich die Zeilen davor nicht überlappen. Deshalb beenden Zeilen laufender Transaktionen und eigene Zeilen, deren Prüfung noch aussteht, die Suche nicht. Der Kommentar am Anfang von `execIndexing.c` enthält eine Begründung, warum so keine Überlappung verloren geht.

**Code:** `check_exclusion_or_unique_constraint` und alle Funktionen `overlap_scan_*`, `ExecInitOverlapSearch`, `ExecOverlapSearchDone` und `has_postponed_rows` in `execIndexing.c`, `PeriodKeyCanUseBtree` und `GetOverlapOpClass` (`indexcmds.c`), `make_overlap_clause` (`indxpath.c`), `nodeIndexscan.c`, `btcostestimate` (`selfuncs.c`), `parallel.c`.

Fragen:

1. **Die Begründung:** Versuche, sie zu widerlegen. Gibt es eine Reihenfolge von zwei, drei oder vier Transaktionen, bei der beide Prüfungen die andere Zeile übersehen? Denke an abgebrochene Transaktionen, Zeilen, die gerade gelöscht werden, HOT-Ketten und Zeilen, die zwischen zwei Schritten der Suche sichtbar werden oder verschwinden.
2. **Ausstehende Prüfungen:** Fehlt je eine Zeile in dieser Liste, oder verschwindet sie zu früh? Denke an Savepoints, `SET CONSTRAINTS`, Trigger, die mitten im Befehl Zeilen einfügen, Partitionswechsel, `DEFERRABLE`, abgeschaltete Trigger und `session_replication_role = replica`.
3. **Lesen:** Kann eine Abfrage zu früh aufhören? Denke an alte Snapshots, `CREATE INDEX CONCURRENTLY`, `REINDEX CONCURRENTLY`, `ALTER TABLE ... ADD CONSTRAINT` bei offenen älteren Snapshots, Cursor, `READ COMMITTED` mitten in einem Befehl, Parallelarbeiter und Hot-Standby-Server.
4. **Werte:** Stimmen leere Zeiträume, offene Enden, `infinity`, `NULL` in der Periode oder in anderen Spalten, `NULLS NOT DISTINCT`, Zeitstempel mit Zeitzone und Spalten mit nichtdeterministischer Sortierung?
5. **Andere Benutzer des Schlüssels:** Arbeiten Fremdschlüssel, `ON CONFLICT`, `ON OVERLAP`, `REPLICA IDENTITY`, logische Replikation, `CLUSTER`, `LIKE`, `ATTACH PARTITION`, `pg_dump`, `pg_upgrade` und `amcheck` richtig? Gibt es Code, der einen eindeutigen B-Baum-Index für einen gewöhnlichen eindeutigen Schlüssel hält und deshalb etwas Falsches folgert, etwa im Planer?
6. **Laufzeit:** Gibt es einen gewöhnlichen Fall, in dem die Suche alle Versionen eines Schlüssels liest oder der Planer einen viel schlechteren Plan wählt als vorher?

**Vergleich:** Führe dieselben Befehle auf beiden Servern aus und vergleiche Ergebnis und Fehlercode. Unterschiede sind ein Befund, wenn sie nicht unter „Bekannt“ stehen.

## Aufgabe 3: Systemzeit erneuern und anpassen

- **`762c206a`:** Hat eine Transaktion ihre Systemzeit noch nicht benutzt, nimmt sie bei einem Zeitkonflikt eine neue. Wurde sie benutzt, auch durch `pg_system_time()`, bleibt sie, und es kommt `40001` oder die Anpassung mit `ADJUST`. Kann eine schon gespeicherte oder gelesene Systemzeit nachträglich erneuert werden, auch über Savepoints, Cursor, Parallelarbeiter und Trigger? Liefert `AS OF` danach je einen falschen Stand?
- **`9a15dd16`:** Das ist die Korrektur deiner Befunde aus Runde 4. Führe deine Abläufe von damals noch einmal aus. Die Systemzeit wird erst angepasst, wenn die Zeile alle Constraints und Policies bestanden hat. Stimmt das auf jedem Weg?

## Aufgabe 4: Kleinere Korrekturen

Lies `git show 51ffe888 d2d2f8bc 62b9909f 3c9d4c1b`. Ist eine Korrektur unvollständig, oder schafft sie einen neuen Fehler? Gibt es dasselbe Muster an anderer Stelle?

## Aufgabe 5: Zufallstest und Last

1. **Eigener Zufallstest.** Schreibe ein Programm, das mit mehreren Sitzungen zufällige Befehle auf wenigen Schlüsseln ausführt: `INSERT`, `ON OVERLAP`, `UPDATE`, `DELETE` und `MERGE`, mit und ohne `FOR PORTION OF`, dazu Savepoints, Rollback und `DEFERRABLE`. Prüfe zwischendurch und am Ende **ohne den Schlüsselindex** (`SET enable_indexscan = off; SET enable_indexonlyscan = off; SET enable_bitmapscan = off`), dass sich keine Zeilen überlappen und keine Änderung verloren ging. Baue einen absichtlichen Fehler in deine Prüfung ein und zeige, dass sie ihn findet.
2. **Lastskript aus Runde 3.** Lücken, Überlappungen und Meldungen müssen überall 0 sein. Mit Debug-Build dauert es einige Minuten. Abbrüche mit 40001 und 40P01 sind normal.

   ```bash
   awk '/^#!\/bin\/bash/{p=1} p&&/^```/{exit} p' GEMINI-RUNDE-3.md > befunde/runde-5/last.sh
   PATH="$NEU/bin:$PATH" bash befunde/runde-5/last.sh 5585
   ```

3. Suche danach in `/tmp/review5-neu.log` nach `TRAP`, `PANIC` und `terminated by signal`.

## Bekannt: kein Befund

Zum Neustart:

- Der Befehl wertet Ausdrücke erneut aus, auch flüchtige Funktionen. Sequenzen können Nummern überspringen.
- Tabellen nur mit Bereichsspalte, ohne `PERIOD FOR`: Ein gewöhnliches `UPDATE` oder `DELETE` übersieht in `READ COMMITTED` weiterhin die Reste eines gleichzeitigen `FOR PORTION OF`.
- `SELECT ... FOR UPDATE` liefert nach dem Warten nur die geänderte Zeile, nicht die Reste.
- In `READ COMMITTED` sieht ein Befehl keine Zeilen, die nach seinem Start eingefügt wurden, solange er nicht neu beginnt. Das ist normales Verhalten von PostgreSQL.
- `ON OVERLAP FILL` unterhalb von `SERIALIZABLE`: Löscht eine andere Sitzung dieselbe Portion, nachdem `FILL` gelaufen ist, aber bevor es festgeschrieben ist, übersieht sie die neuen Zeilen.

Zu den B-Baum-Schlüsseln:

- Schlüssel auf einer Bereichsspalte ohne `PERIOD FOR` und Schlüssel mit einer Spalte ohne B-Baum-Operatorklasse bleiben bei GiST.
- Eine Prüfung kann früher enden als mit GiST und wartet dann nicht auf eine andere offene Transaktion. Dadurch kann eine andere der beiden Transaktionen scheitern, oder eine Verklemmung bleibt aus. Beide dürfen aber nie mit überlappenden Zeilen festschreiben.
- Abfragen nach einem Zeitraum über alle Schlüssel hinweg brauchen einen eigenen Index.
- Aufschiebbare Schlüssel nutzen beim Lesen die schnelle Suche nicht.
- Werden Prüfungen abgeschaltet, etwa bei der Replikation in aufschiebbare Schlüssel, können überlappende Zeilen entstehen. Eine spätere Prüfung kann dann einen Konflikt übersehen.
- Ein Datenverzeichnis des alten Stands läuft weiter, seine Schlüssel behalten GiST. `pg_upgrade` von einem älteren Stand dieser Erweiterung mit solchen Schlüsseln geht nicht.

Ältere Punkte: alles unter „Bekannt“ in `GEMINI-RUNDE-3.md` und `GEMINI-RUNDE-4.md` und unter „Neue bekannte Lücken“ in `GEMINI-RUNDE-2.md`. Ausnahme: Der Punkt „Constraints doppelt“ aus Runde 3 gilt nicht mehr.

Melde einen dieser Punkte nur, wenn die Folgen schlimmer sind als beschrieben.

## So berichtest du

`befunde/runde-5/bericht.md` hat diesen Aufbau:

1. **Urteil** in einer Zeile: keine Befunde, Befunde ohne Datenverlust, oder Befunde mit Datenverlust oder Rechteproblem.
2. **Stand:** geprüfter Commit und ob du gebaut und getestet hast.
3. **Befunde**, die schwersten zuerst, jeweils so:

```
### R5-<Nummer>: <ein Satz, was falsch ist>
- Schwere: kritisch | hoch | mittel | niedrig
- Herkunft: neu durch <Commit> | älter | unklar
- Stelle: <Datei:Zeile, Funktion>
- Nachweis: ausgeführt | nur gelesen
- Ablauf: <SQL, Skript oder Spec, alle Sitzungen, vollständig im Bericht>
- Erwartet: <Ergebnis nach den Regeln>
- Tatsächlich: <Ergebnis oder Fehlermeldung>
- Ursache: <warum der Code das tut>
- Sicherheit der Aussage: hoch | mittel | niedrig
```

4. **Antworten** auf jede Frage der Aufgaben 1 bis 4, kurz, mit der gelesenen Stelle oder dem ausgeführten Ablauf.
5. **Zufallstest und Last:** Zahl der Transaktionen, Ergebnis und die Ausgabe des Lastskripts.
6. **Einsatz:** Würdest du die Teile Neustart und B-Baum-Schlüssel produktiv einsetzen? Höchstens fünf Sätze.
7. **Nicht geprüft:** alles, was offen blieb.

| Schwere | Bedeutung |
| --- | --- |
| kritisch | stiller Datenverlust, falsche Ergebnisse ohne Fehler, umgangene Rechte |
| hoch | Absturz, Verklemmung, Dump oder Replikation bricht im normalen Gebrauch |
| mittel | unnötiger Fehler oder falsches Verhalten in seltenen Fällen |
| niedrig | falsche Meldung, Dokumentation weicht ab |

Die letzte Zeile lautet `Bericht abgeschlossen`. Schreibe Abläufe vollständig in den Bericht, denn nur diese eine Datei wird weitergegeben.
