# Prüfauftrag, Runde 7: Zurücknehmen und Neustarten eines Befehls

Du prüfst fremden Code. Du suchst Fehler und meldest sie. Du änderst nichts.

Dieser Branch enthält PostgreSQL 19 mit einer bitemporalen Erweiterung im Kern: Gültigkeitszeiten (`PERIOD FOR`, `FOR PORTION OF`), Systemversionierung mit History-Tabellen, Zeitreisen, eigene Rechte für alte Versionen und deren Löschung. Ein KI-Modell hat den Code geschrieben. In Runde 6 hast du den Stand `8bccfb8d` geprüft. Alle zwölf Befunde haben sich bestätigt und sind behoben.

Zwei Dinge sind seitdem neu, und noch niemand hat sie unabhängig geprüft. Nur um sie geht es in dieser Runde:

1. **Zurücknehmen und neu starten:** Trifft ein Befehl in `READ COMMITTED` auf eine gleichzeitig geänderte Zeile, nachdem er selbst schon Zeilen geändert hat, nimmt er seine Änderungen zurück und beginnt von vorn. Vorher endete er mit `40001`.
2. **Die Korrekturen aus Runde 6.**

Ein Fehler im ersten Teil bleibt leicht unbemerkt: Eine Änderung fehlt oder wirkt doppelt, ohne dass eine Meldung erscheint. Danach suchst du vor allem.

| Aufgabe | Inhalt | Commits |
| --- | --- | --- |
| 1 | Zurücknehmen und neu starten (Schwerpunkt) | `23b609b2` |
| 2 | Korrekturen aus Runde 6 | `2ce069dc`, `679cfa97`, `f3a74f91`, `0b25d8bd` |
| 3 | Beides zusammen und mit dem Rest der Erweiterung | `1f40d728`, `44634299` |
| 4 | Zufallstest und Last | alle |

## Regeln für dich

1. **Nur Befunde.** Ändere keine vorhandene Datei, committe nichts, öffne keinen Pull Request und kein Issue. Schreiben darfst du nur in den Ordner `befunde/runde-7/` im Checkout, in den Installationsordner `$HOME/pg-review7` und nach `/tmp`. Dateien, die beim Bauen und Testen entstehen, sind erlaubt.
2. **Ein einziger Bericht.** Er heißt `befunde/runde-7/bericht.md`. Ergänze ihn nach jeder Aufgabe, damit nichts verloren geht. Gib ihn am Ende auch als Antwort aus.
3. **Ohne Rückfragen.** Bearbeite die Aufgaben in der Reihenfolge der Tabelle. Liegt schon ein angefangener Bericht vor, mache dort weiter. Reicht eine Sitzung nicht, nenne die letzte fertige Aufgabe. Kürze keine, nur um alle zu schaffen.
4. **Belege statt Vermutungen.** Jeder Befund nennt Datei und Zeile und den Weg, auf dem der Fehler eintritt. Führe wenn möglich einen Testfall aus und schreibe, ob du ihn ausgeführt oder den Code nur gelesen hast.
5. **Glaube den Kommentaren im Code nicht.** Sie stammen vom selben Modell wie der Code. Prüfe, ob ihre Begründungen stimmen.
6. **Findest du keinen Fehler, schreibe das.** Das ist ein gutes Ergebnis. Nenne, was du geprüft hast. Erfinde nichts. Stil und Benennung interessieren nicht.
7. **Vergleiche mit unverändertem PostgreSQL,** bevor du etwas meldest, das auch ohne die Erweiterung vorkommen kann. Den unveränderten Code zeigt `git show ca30c04b:<Datei>`.
8. **Beende nur Server und Prozesse, die du selbst gestartet hast**, immer über deren Datenverzeichnis oder Prozessnummer.
9. Berichte früherer Runden in `befunde/` darfst du lesen und nutzen, aber nicht ändern.

## Der Stand

Geprüft wird `44634299`. Dieser Branch enthält genau diesen Code und dazu nur die Aufträge. Kontrolliere das zuerst:

```bash
git merge-base --is-ancestor 44634299 HEAD && git diff --stat 44634299 HEAD
```

Erwartet: genau `GEMINI.md` und `GEMINI-RUNDE-1.md` bis `GEMINI-RUNDE-6.md`. Kommt ein Fehler oder mehr, führe `git pull --ff-only` aus. Hilft das nicht, brich ab und melde es.

| Was | Befehl |
| --- | --- |
| Alles seit Runde 6 | `git diff 8bccfb8d 44634299` |
| Nur das Zurücknehmen, auf dem heutigen Stand | `git diff 0b25d8bd 44634299` |
| Nur die Korrekturen aus Runde 6 | `git diff 8bccfb8d 0b25d8bd` |
| Die ganze Erweiterung | `git diff ca30c04b 44634299` |

Die Dokumentation liegt in `doc/src/sgml/`, das Verhalten beim Neustart steht in `dml.sgml` und `mvcc.sgml`. Widersprechen sich Code und Dokumentation, ist das ein Befund.

## Bauen

Nötig sind ein C-Compiler, `make`, `bison`, `flex`, `perl` und für die TAP-Tests das Perl-Modul `IPC::Run`. PostgreSQL läuft nicht als `root`, nimm einen normalen Benutzer.

```bash
git clone --depth 200 --branch bitemporal/review-gemini-7 https://github.com/rpx99/postgres bitemporal-review-7
cd bitemporal-review-7
export INST="$HOME/pg-review7"
./configure --prefix="$INST" --enable-cassert --enable-debug \
    --enable-tap-tests --enable-injection-points --without-icu --without-readline
make -s -j"$(nproc)" world-bin && make -s install-world-bin
mkdir -p befunde/runde-7
"$INST/bin/initdb" -A trust -D /tmp/review7
"$INST/bin/pg_ctl" -w -D /tmp/review7 -o "-p 5588 -k /tmp -c listen_addresses= -c max_prepared_transactions=20" -l /tmp/review7.log start
```

Ein Datenverzeichnis aus Runde 6 benutzt du nicht weiter. Kannst du nicht bauen, lies nur und sage das am Anfang des Berichts.

Eigene Abläufe mit mehreren Sitzungen:

```bash
src/test/isolation/isolationtester "host=/tmp port=5588 dbname=postgres" < befunde/runde-7/probe.spec
```

Beispiel für `probe.spec`. Sitzung 2 hat Zeile 1 schon geändert, wenn sie auf Zeile 2 wartet:

```
setup
{
  CREATE TABLE p (id int NOT NULL, f date, t date, x int, PERIOD FOR v (f, t),
                  PRIMARY KEY (id, v WITHOUT OVERLAPS)) WITH SYSTEM VERSIONING;
  INSERT INTO p VALUES (1, '2026-01-01', '2027-01-01', 0), (2, '2026-01-01', '2027-01-01', 0);
}
teardown { DROP TABLE p; }

session s1
step b1 { BEGIN; }
step u1 { UPDATE p FOR PORTION OF v FROM '2026-04-01' TO '2026-07-01' SET x = 1 WHERE id = 2; }
step c1 { COMMIT; }

session s2
step u2 { UPDATE p SET x = x + 10 RETURNING id, f, t, x; }
step q2 { SELECT id, f, t, x FROM p ORDER BY id, f; }
step h2 { SELECT count(*) FROM p FOR SYSTEM_TIME ALL; }

permutation b1 u1 u2 c1 q2 h2
```

Erwartet: vier Zeilen mit `x` = 10, 10, 11 und 10, insgesamt neun Versionen: vier aktuelle, eine alte von Sitzung 1 und vier alte von Sitzung 2.

Die vorhandenen Tests bestehen beim Entwickler, für das Zurücknehmen ist es `statement-undo.spec`. Wiederhole sie nicht nur, sondern suche Fälle, die ihnen fehlen:

```bash
make -C src/test/regress check
make -C src/test/isolation check
```

## Aufgabe 1: Zurücknehmen und neu starten

Das ist der Schwerpunkt.

**Das muss gelten.**

- Die Regel gilt in `READ COMMITTED` für `FOR PORTION OF`, für `ON OVERLAP REPLACE` und `FILL` und für jedes `UPDATE`, `DELETE` und `MERGE` auf Tabellen mit Periode. Alle anderen Tabellen verhalten sich wie im unveränderten PostgreSQL.
- Das Ergebnis ist dasselbe, als wäre der ganze Befehl erst nach der anderen Transaktion gestartet. Oder er endet mit einem Fehler, und nichts von ihm bleibt.
- Alles, was zur Transaktion gehört, geschieht genau einmal: Änderungen, zurückgegebene Zeilen, Zeilenzahl, Trigger und was sie schreiben, Transition Tables, aufgeschobene Prüfungen, Aktionen von Fremdschlüsseln, alte Versionen und Zusatzzeilen für Löschungen.
- Frühere Befehle derselben Transaktion bleiben unberührt, auch ihre Savepoints, Sperren, Cursor und Systemzeit.
- Unter Last kommt jeder Befehl irgendwann ans Ende oder endet mit einem Fehler. Er beginnt nicht endlos neu.

**So arbeitet der Code.** Der Befehl holt die zweite Quellzeile, bevor er die erste ändert (`ExecFetchSourceRow`). Gibt es eine, startet er eine interne Untertransaktion (`ExecProtectRestart`). Auch `BEFORE`-Trigger, `REPLACE` und `FILL` können sie nötig machen. Gibt es keine zweite Zeile, soll ein Konflikt nur vor der ersten Änderung auffallen können. Die Untertransaktion endet in `ExecuteRestartablePlan`, noch vor den `AFTER`-Triggern. Bei einem Konflikt wird sie zurückgerollt, und `ProcessQuery` oder `_SPI_execute_plan` starten den Befehl neu. Der nächste Versuch sperrt zuerst alle Zeilen, die er ändern wird (`ExecLockTargetRows`), und behält diese Sperren.

**`40001` bleibt** in diesen Fällen: wenn eine Funktion in `WHERE` oder `SET` SQL ausgeführt hat, bevor die erste Zeile geändert war, bei Fremdtabellen, änderndem `WITH`, `WHERE CURRENT OF`, Regeln, SQL-Funktionen, Aktionen von Fremdschlüsseln, `ERASE` und den Befehlen für die History, bei gleichzeitig geänderten Partitionen, bei echten Konflikten der Systemzeit und immer in `REPEATABLE READ` und `SERIALIZABLE`.

**Code:** `execMain.c` (`ExecRestartAgainFlags`, `ExecuteRestartablePlan`, `ExecRequestRestart`, `CommandIsUnchanged`, `ExecProtectRestart`), `nodeModifyTable.c` (`ExecPrepareRestart`, `ExecNextSourceRow`, `ExecFetchSourceRow`, `ExecLockTargetRows`, `ExecReplaceOverlaps`, `ExecPrepareFill`), `trigger.c` (`AfterTriggerProtectQuery`, `AfterTriggerForgetQuery`), `execVersioning.c` (`ExecVersioningDiscard`), `systime.c` (`RefreshSystemTime`), `spi.c` (`_SPI_forward_rows`), `pquery.c`, `tstoreReceiver.c`.

Fragen, als Startpunkte und nicht als Grenzen:

1. **Schutz fehlt:** Stimmt die Annahme, dass ohne zweite Quellzeile kein Konflikt nach einer eigenen Änderung auffallen kann? Denke an Restzeilen von `FOR PORTION OF`, Wechsel der Partition, `MERGE`, `REPLACE` und `FILL` mit mehreren vorhandenen Zeilen, Trigger und Fremdschlüssel. Kann der Schutz zu spät beginnen?
2. **Doppelt oder verloren:** Welche Wirkung liegt außerhalb der Untertransaktion und wird beim Zurücknehmen nicht verworfen? Welche liegt darin und geht verloren, obwohl sie bleiben muss? Prüfe `RETURNING` über jeden Weg (Client, erweitertes Protokoll, PL/pgSQL mit `RETURN QUERY`, `FOR ... IN`, `INTO` und `GET DIAGNOSTICS`, andere PL-Sprachen, SPI), Transition Tables, aufgeschobene Trigger, `WITHOUT GAPS`, gelöschte Zeilen mit `ON DELETE ADD EXTRA ROW`, die Statistik (`pg_stat_*`) und `NOTIFY`.
3. **Lebensdauer:** Die Untertransaktion beginnt mitten im laufenden Plan und endet, während dessen Zustand weiterlebt. Was gehört ihr, wird danach aber noch benutzt, und umgekehrt? Denke an Speicher, `ResourceOwner`, Snapshots, Buffer-Pins, temporäre Dateien, Cursor, zwischengespeicherte Pläne, offene Tabellen, SQL-Funktionen und Funktionen, die mehrere Zeilen liefern, sowie parallele Pläne unter dem Befehl.
4. **Verschachtelung:** Funktionen und Trigger, die selbst solche Befehle ausführen, `EXCEPTION`-Blöcke, Savepoints vor und nach dem Befehl, `DO`-Blöcke und Prozeduren mit `COMMIT`. Was geschieht, wenn innerer und äußerer Befehl beide neu starten müssen?
5. **Fehler:** Bleibt nach einem Fehler in jedem Augenblick alles sauber? Denke an Fehler in Triggern, Ausdrücken und Prüfungen, `statement_timeout`, `lock_timeout`, `pg_cancel_backend`, Verklemmung, zu wenig Speicher und Fehler während des Zurückrollens. Danach muss die Transaktion mit `ROLLBACK TO` und mit einem `EXCEPTION`-Block weiterlaufen können. Meldung, Fehlerstelle und Kontext müssen stimmen.
6. **Vorabsperren:** Findet `ExecLockTargetRows` dieselben Zeilen, die der Befehl danach ändert, obwohl der Plan zweimal läuft? Denke an flüchtige Funktionen, Unterabfragen, InitPlans, `LIMIT`, Sortierung, Hash- und Merge-Joins, parallele Pläne, `MERGE` mit `NOT MATCHED BY SOURCE`, Partitionen und an Sperren derselben Zeile in äußerer und innerer Transaktion (Multixacts).
7. **Zweite Zeile zu früh geholt:** Ändert sich etwas daran, dass die zweite Quellzeile berechnet wird, bevor die erste geändert ist? Bleiben beide Zeilen in ihren Slots gültig? Tabellen ohne Periode dürfen gar keinen Unterschied zeigen.
8. **Systemzeit:** Der neue Versuch kann eine spätere Systemzeit nehmen. Kann eine Zeit wechseln, die ein früherer Befehl, ein Trigger oder `pg_system_time()` schon benutzt oder gezeigt hat? Passen History und `AS OF` danach zusammen, auch mit `TIME CONFLICT ADJUST`?
9. **Endlos und Verklemmungen:** Gibt es einen Ablauf, der ohne Ende neu startet, etwa bei `ON OVERLAP`, wo das Vorabsperren entfällt? Gibt es Verklemmungen zwischen zwei Befehlen, die dieselben Zeilen in derselben Reihenfolge ändern? Verklemmungen bei verschiedener Reihenfolge sind bekannt.
10. **Umgebung:** Viele Untertransaktionen in einer Transaktion (mehr als 64), `PREPARE TRANSACTION`, logische Replikation mit und ohne `streaming`, Hot Standby, Wiederherstellung nach Absturz, `track_commit_timestamp` und Erweiterungen, die sich in den Executor einhängen (`auto_explain`, `pg_stat_statements`).
11. **Rechte und Policies:** Können sich RLS, Rechte oder Pläne zwischen zwei Versuchen so ändern, dass der neue Versuch mehr darf oder sieht, als er soll?

## Aufgabe 2: Korrekturen aus Runde 6

Lies `git show 2ce069dc 679cfa97 f3a74f91 0b25d8bd`. Führe deine Abläufe R6-1 bis R6-12 noch einmal aus. Prüfe für jede Korrektur drei Dinge: Ist sie vollständig? Gibt es dasselbe Muster an anderer Stelle? Schafft sie einen neuen Fehler?

| Befund | Was geändert wurde |
| --- | --- |
| R6-1 | Auch partitionierte Tabellen ohne Partition stehen in `inheritanceSets`. |
| R6-2 | Der Schlüssel der gespeicherten Fremdschlüsselabfragen enthält die Nummer der History-Tabelle. |
| R6-3 | Vor jedem inneren Befehl und jeder Untertransaktion werden gesammelte alte Versionen aller laufenden Befehle geschrieben (`ExecVersioningFlushPending`). |
| R6-4 | Die History wird mit einem neuen Schlüssel verglichen, sobald der Index gültig wird, auch bei `REINDEX`, umgeschriebenen Tabellen und Indizes partitionierter Tabellen (`CheckNewHistoryKey`). |
| R6-5 | `ATTACH PARTITION` sperrt die History vor dem Vergleich gegen Schreiber. |
| R6-6 | Wartung und Löschen der History benutzen eine eigene Sperre für die Statistik (`LockStatistics`). |
| R6-7 | `ON OVERLAP REPLACE` und `ON CONFLICT` passen die Systemzeit erst an, wenn die Zeile geschrieben wird. |
| R6-8 | `SystemTimeIsStale` vergleicht nicht mehr mit dem Beginn des Befehls. |
| R6-9 | Die Auswahl der Zeitbedingung berücksichtigt Bedingungen aus Joins. |
| R6-10 | Import und `pg_check_versioning()` prüfen, ob die Art der Änderung zur Systemzeit passt. |
| R6-11 | `DETACH` löscht zuerst und liest bei gleichzeitigen Änderungen neu. |
| R6-12 | Die Spalte für die Art der Änderung lässt sich mit `ON DELETE ADD EXTRA ROW` nicht schwärzen. |
| Eigener Fund | Wird eine Partition zwischen Planung und Start eines Befehls angehängt, endet er bei Tabellen mit Periode mit `40001` (`CheckInheritanceSets` am Ende von `InitPlan`). |

Besondere Fragen:

1. **Gesammelte Versionen:** Stimmt die Liste der laufenden Befehle (`pending_versionings`) bei Fehlern, Savepoints, Cursorn, Triggern und verschachtelten Befehlen? Wird etwas doppelt, zu früh oder gar nicht geschrieben? Kann ein Cursor, der vor dem Befehl geöffnet wurde, falsche Zeilen liefern?
2. **Gültige Schlüssel:** Kann `svvalid` jetzt noch falsch stehen, wenn mehrere Indizes, Unterpartitionen, ein Abbruch oder zwei Sitzungen zusammenkommen? Geht `pg_dump` mit Wiederherstellen danach immer?
3. **Sperren:** Schafft eine der neuen Sperren eine Verklemmung oder blockiert sie gewöhnliche Leser und Schreiber? Fehlt die Statistik der Tabelle, wenn die Sperre nicht zu haben ist?
4. **Planung und Start:** Gibt es außer Partitionen noch etwas, das sich in dieser Lücke ändern kann, ohne dass der Befehl es merkt? Kommt das neue `40001` auch bei Befehlen, die gar nicht betroffen sind, etwa bei gespeicherten Plänen?

## Aufgabe 3: Zusammenspiel

Die beiden Neuerungen entstanden getrennt und wurden dann zusammengeführt. Führe diese Fälle aus, möglichst mit drei Sitzungen, und lasse den Befehl jedes Mal erst nach eigenen Änderungen auf den Konflikt treffen:

1. Eine Funktion in `SET` oder ein Trigger führt SQL aus, während der Befehl alte Versionen gesammelt hat. Danach nimmt er sich zurück. Die History enthält genau die richtigen Versionen.
2. Während der Befehl wartet, führt eine andere Sitzung `ATTACH` oder `DETACH PARTITION`, `CREATE INDEX CONCURRENTLY`, `ERASE`, `DELETE HISTORY` oder `pg_maintain_history()` aus.
3. `MERGE` und `FOR PORTION OF` verschieben Zeilen in eine andere Partition, mit Fremdschlüssel mit `PERIOD`, RLS und Triggern.
4. Tabellen mit `ON DELETE ADD EXTRA ROW` und den Spalten für Benutzer und Art der Änderung. Nach dem Neustart steht in jeder Version der richtige Benutzer und die richtige Art, und jede Löschung hat genau eine Zusatzzeile.
5. `TIME CONFLICT ADJUST` zusammen mit dem Neustart, wenn die Transaktion ihre Systemzeit schon benutzt hat und wenn nicht.
6. Aufschiebbarer Schlüssel, `WITHOUT GAPS` und `SET CONSTRAINTS` in derselben Transaktion.
7. Was in Runde 6 unter „Nicht geprüft“ stand: Fremdtabellen mit `postgres_fdw`, auch als Partition, zusammen mit `FOR PORTION OF` und dem Neustart.

## Aufgabe 4: Zufallstest und Last

1. **Eigener Zufallstest mit Vergleich je Tag.** Mindestens acht Sitzungen ändern in `READ COMMITTED` wenige Schlüssel. Jeder Befehl trifft zwei oder mehr Zeilen und zählt auf jeden Tag seines Zeitraums einen zufälligen Betrag auf (`UPDATE` und `MERGE`, mit und ohne `FOR PORTION OF`). Schreibe in derselben Transaktion in eine einfache Tabelle, welcher Betrag für welche Schlüssel und Tage gelten soll. Mische Savepoints, Rollback, `EXCEPTION`-Blöcke, `RETURNING` und einen `AFTER`-Trigger dazu, der jede geänderte Zeile zählt. Lasse den Test mit einfachen und versionierten, partitionierten und nicht partitionierten Tabellen laufen, einmal auch mit einer Sitzung, die Partitionen an- und abhängt. Prüfe zwischendurch und am Ende **ohne den Schlüsselindex** (`SET enable_indexscan = off; SET enable_indexonlyscan = off; SET enable_bitmapscan = off`):
   - Je Schlüssel und Tag stimmt der Wert mit der Summe der festgeschriebenen Beträge überein.
   - Keine Zeilen eines Schlüssels überlappen.
   - Die Zahl der Trigger-Einträge passt zu den geänderten Zeilen.
   - `pg_check_versioning()` liefert keine Zeile.
   - `AS OF` zu früheren Zeitpunkten liefert, was damals festgeschrieben war.

   Zähle, wie oft Befehle wirklich zurückgenommen wurden, zum Beispiel mit einem Haltepunkt, einer Ausgabe im Debugger oder dem Vergleich der Transaktionsnummern. Ohne solche Fälle sagt der Test nichts. Baue einen absichtlichen Fehler in deine Prüfung ein und zeige, dass sie ihn findet.
2. **Zweiter Lauf** mit `INSERT ... ON OVERLAP REPLACE` und `FILL`, `DELETE` und Fremdschlüsseln. Hier genügen die letzten vier Prüfungen und die Frage, ob Kindzeilen ohne Eltern bleiben.
3. **Lastskript aus Runde 3.** Lücken, Überlappungen und Meldungen müssen überall 0 sein. Mit Debug-Build dauert es einige Minuten. Abbrüche mit `40001` und `40P01` sind normal.

   ```bash
   awk '/^#!\/bin\/bash/{p=1} p&&/^```/{exit} p' GEMINI-RUNDE-3.md > befunde/runde-7/last.sh
   PATH="$INST/bin:$PATH" bash befunde/runde-7/last.sh 5588
   ```

4. Suche danach in `/tmp/review7.log` nach `TRAP`, `PANIC`, `WARNING`, `terminated by signal` und `XX000`. Die Warnung `system time adjusted to` gehört zu `TIME CONFLICT ADJUST` und ist normal.

## Bekannt: kein Befund

Zum Zurücknehmen und Neustarten:

- **Verklemmungen:** Ändern zwei Befehle dieselben Zeilen in verschiedener Reihenfolge, endet einer mit `40P01`. Das kommt jetzt häufiger vor, weil Befehle warten statt abzubrechen, und der Durchsatz sinkt dann stark. Eine feste Reihenfolge beim Sperren ist erst für später geplant.
- **Transaktionsnummern:** Ein Befehl, der mehrere Zeilen ändert, verbraucht eine zusätzliche Nummer.
- **Mehrfach ausgeführt:** Ausdrücke, auch flüchtige Funktionen, werden bei jedem Versuch neu ausgewertet, beim Vorabsperren noch einmal mehr. Sequenzen überspringen Nummern. Meldungen und direkt aufgerufene Funktionen wie `pg_advisory_lock` können mehrfach wirken.
- **Sperren:** Zeilensperren aus dem Vorabsperren bleiben bis zum Ende der Transaktion.
- **Alle Ausnahmen mit `40001`,** die oben in Aufgabe 1 stehen.

Zu den Korrekturen aus Runde 6:

- Wird während eines Befehls oder zwischen Planung und Start eine Partition an- oder abgehängt, kommt bei Tabellen mit Periode `40001`.
- Tabellen ohne Periode verhalten sich in dieser Lücke wie im unveränderten PostgreSQL.

Ältere Punkte: „Bekannt“ in `GEMINI-RUNDE-3.md` bis `GEMINI-RUNDE-6.md`, „Neue bekannte Lücken“ in `GEMINI-RUNDE-2.md` und „Bekannte Lücken“ der Teile in `GEMINI-RUNDE-1.md`. Nicht mehr gültig sind „Constraints doppelt“ aus Runde 3 und jede ältere Aussage, nach der ein Befehl nach eigenen Änderungen in `READ COMMITTED` immer mit `40001` endet.

Melde einen dieser Punkte nur, wenn die Folgen schlimmer sind als beschrieben.

## So berichtest du

`befunde/runde-7/bericht.md` hat diesen Aufbau:

1. **Urteil** in einer Zeile: keine Befunde, Befunde ohne Datenverlust, oder Befunde mit Datenverlust oder Rechteproblem.
2. **Stand:** geprüfter Commit und ob du gebaut und getestet hast.
3. **Befunde**, die schwersten zuerst, jeweils so:

```
### R7-<Nummer>: <ein Satz, was falsch ist>
- Schwere: kritisch | hoch | mittel | niedrig
- Herkunft: Zurücknehmen | Korrektur aus Runde 6 | älter | unklar
- Stelle: <Datei:Zeile, Funktion>
- Nachweis: ausgeführt | nur gelesen
- Ablauf: <SQL, Skript oder Spec, alle Sitzungen, vollständig im Bericht>
- Erwartet: <Ergebnis nach den Regeln>
- Tatsächlich: <Ergebnis oder Fehlermeldung>
- Ursache: <warum der Code das tut>
- Sicherheit der Aussage: hoch | mittel | niedrig
```

4. **Antworten** auf jede Frage der Aufgaben 1 und 2, kurz, mit der gelesenen Stelle oder dem ausgeführten Ablauf. Dazu eine Zeile für jeden Ablauf R6-1 bis R6-12: behoben oder nicht.
5. **Zusammenspiel:** Ergebnis je Fall aus Aufgabe 3.
6. **Zufallstest und Last:** Zahl der Transaktionen und der zurückgenommenen Befehle, Abweichungen und die Ausgabe des Lastskripts.
7. **Einsatz:** Ist das Zurücknehmen reif, oder wäre ein Fehler `40001` an manchen Stellen sicherer? Höchstens fünf Sätze.
8. **Nicht geprüft:** alles, was offen blieb.

| Schwere | Bedeutung |
| --- | --- |
| kritisch | stiller Datenverlust, falsche Ergebnisse ohne Fehler, umgangene Rechte |
| hoch | Absturz, Verklemmung, Dump oder Replikation bricht im normalen Gebrauch |
| mittel | unnötiger Fehler oder falsches Verhalten in seltenen Fällen |
| niedrig | falsche Meldung, Dokumentation weicht ab |

Die letzte Zeile lautet `Bericht abgeschlossen`. Schreibe Abläufe vollständig in den Bericht, denn nur diese eine Datei wird weitergegeben.
