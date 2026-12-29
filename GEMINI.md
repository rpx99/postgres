# Prüfauftrag, Runde 8: Sperren in fester Reihenfolge und Korrekturen aus Runde 7

Du prüfst fremden Code. Du suchst Fehler und meldest sie. Du änderst nichts.

Dieser Branch enthält PostgreSQL 19 mit einer bitemporalen Erweiterung im Kern: Gültigkeitszeiten (`PERIOD FOR`, `FOR PORTION OF`), Systemversionierung mit History-Tabellen, Zeitreisen, eigene Rechte für alte Versionen und deren Löschung. Ein KI-Modell hat den Code geschrieben. In Runde 7 hast du geprüft, wie ein Befehl seine Änderungen zurücknimmt und neu startet (Stand `44634299`). Von deinen zwölf Befunden haben sich elf ganz und einer zur Hälfte bestätigt. Alles Bestätigte ist behoben.

Zwei Dinge sind seitdem neu, und noch niemand hat sie unabhängig geprüft. Nur um sie geht es in dieser Runde:

1. **Weniger Verklemmungen:** Ein Befehl, der neu startet, sperrt seine Zeilen jetzt in der Reihenfolge des Primärschlüssels. Und er nimmt seine Änderungen schon zurück, bevor er auf eine fremde Zeile wartet. Das ist ein Versuch. Dein Bericht hilft bei der Entscheidung, ob er in den Hauptstand kommt.
2. **Die Korrekturen aus Runde 7.**

Ein Fehler hier bleibt leicht unbemerkt: Eine Änderung fehlt oder wirkt doppelt, ohne dass eine Meldung erscheint. Danach suchst du vor allem.

| Aufgabe | Inhalt | Commits |
| --- | --- | --- |
| 1 | Feste Reihenfolge und Zurücknehmen vor dem Warten | `f99de293` |
| 2 | Korrekturen aus Runde 7 | `8bbf6ff9`, `5e41547d`, `f8b1b75f` |
| 3 | Beides zusammen | alle vier |
| 4 | Zufallstest und Last | alle vier |

## Regeln für dich

1. **Nur Befunde.** Ändere keine vorhandene Datei, committe nichts, öffne keinen Pull Request und kein Issue. Schreiben darfst du nur in den Ordner `befunde/runde-8/` im Checkout, in den Installationsordner `$HOME/pg-review8` und nach `/tmp`. Dateien, die beim Bauen und Testen entstehen, sind erlaubt.
2. **Ein einziger Bericht.** Er heißt `befunde/runde-8/bericht.md`. Ergänze ihn nach jeder Aufgabe, damit nichts verloren geht. Gib ihn am Ende auch als Antwort aus.
3. **Ohne Rückfragen.** Bearbeite die Aufgaben in der Reihenfolge der Tabelle. Liegt schon ein angefangener Bericht vor, mache dort weiter. Reicht eine Sitzung nicht, nenne die letzte fertige Aufgabe. Kürze keine, nur um alle zu schaffen.
4. **Belege statt Vermutungen.** Jeder Befund nennt Datei und Zeile und den Weg, auf dem der Fehler eintritt. Führe wenn möglich einen Testfall aus und schreibe, ob du ihn ausgeführt oder den Code nur gelesen hast.
5. **Glaube den Kommentaren im Code nicht.** Sie stammen vom selben Modell wie der Code. Prüfe, ob ihre Begründungen stimmen.
6. **Findest du keinen Fehler, schreibe das.** Das ist ein gutes Ergebnis. Nenne, was du geprüft hast. Erfinde nichts. Stil und Benennung interessieren nicht.
7. **Vergleiche mit unverändertem PostgreSQL,** bevor du etwas meldest, das auch ohne die Erweiterung vorkommen kann. Den unveränderten Code zeigt `git show ca30c04b:<Datei>`.
8. **Beende nur Server und Prozesse, die du selbst gestartet hast**, immer über deren Datenverzeichnis oder Prozessnummer.
9. Berichte früherer Runden in `befunde/` darfst du lesen und nutzen, aber nicht ändern.

## Der Stand

Geprüft wird `f99de293`. Dieser Branch enthält genau diesen Code und dazu nur die Aufträge. Kontrolliere das zuerst:

```bash
git merge-base --is-ancestor f99de293 HEAD && git diff --stat f99de293 HEAD
```

Erwartet: genau `GEMINI.md` und `GEMINI-RUNDE-1.md` bis `GEMINI-RUNDE-7.md`. Kommt ein Fehler oder mehr, führe `git pull --ff-only` aus. Hilft das nicht, brich ab und melde es.

| Was | Befehl |
| --- | --- |
| Alles seit Runde 7 | `git diff 44634299 f99de293` |
| Nur der Versuch mit der Reihenfolge | `git diff f8b1b75f f99de293` |
| Nur die Korrekturen aus Runde 7 | `git diff 44634299 f8b1b75f` |
| Die ganze Erweiterung | `git diff ca30c04b f99de293` |

Die Dokumentation liegt in `doc/src/sgml/`, das Verhalten beim Neustart steht in `dml.sgml` und `mvcc.sgml`. Widersprechen sich Code und Dokumentation, ist das ein Befund.

## Bauen

Nötig sind ein C-Compiler, `make`, `bison`, `flex`, `perl` und für die TAP-Tests das Perl-Modul `IPC::Run`. PostgreSQL läuft nicht als `root`, nimm einen normalen Benutzer.

```bash
git clone --depth 200 --branch bitemporal/review-gemini-8 https://github.com/rpx99/postgres bitemporal-review-8
cd bitemporal-review-8
export INST="$HOME/pg-review8"
./configure --prefix="$INST" --enable-cassert --enable-debug \
    --enable-tap-tests --enable-injection-points --without-icu --without-readline
make -s -j"$(nproc)" world-bin && make -s install-world-bin
mkdir -p befunde/runde-8
"$INST/bin/initdb" -A trust -D /tmp/review8
"$INST/bin/pg_ctl" -w -D /tmp/review8 -o "-p 5589 -k /tmp -c listen_addresses= -c max_prepared_transactions=20" -l /tmp/review8.log start
```

Ein Datenverzeichnis aus einer früheren Runde benutzt du nicht weiter. Kannst du nicht bauen, lies nur und sage das am Anfang des Berichts.

Eigene Abläufe mit mehreren Sitzungen:

```bash
src/test/isolation/isolationtester "host=/tmp port=5589 dbname=postgres" < befunde/runde-8/probe.spec
```

Beispiel für `probe.spec`. Zeile 3 liegt vorn in der Tabelle, Sitzung 2 ändert sie also zuerst und trifft dann auf die gesperrte Zeile 2. Sie nimmt ihre Änderung zurück, sperrt Zeile 1 und wartet auf Zeile 2. Sitzung 1 kommt deshalb noch an Zeile 3. Auf `f8b1b75f` endet dieser Ablauf mit einer Verklemmung:

```
setup
{
  CREATE TABLE p (id int NOT NULL, f date, t date, x int, PERIOD FOR v (f, t),
                  PRIMARY KEY (id, v WITHOUT OVERLAPS)) WITH SYSTEM VERSIONING;
  INSERT INTO p VALUES (3, '2026-01-01', '2027-01-01', 0), (2, '2026-01-01', '2027-01-01', 0),
                       (1, '2026-01-01', '2027-01-01', 0);
}
teardown { DROP TABLE p; }

session s1
step b1 { BEGIN; }
step u2 { UPDATE p FOR PORTION OF v FROM '2026-04-01' TO '2026-07-01' SET x = 1 WHERE id = 2; }
step u3 { UPDATE p SET x = 1 WHERE id = 3; }
step c1 { COMMIT; }

session s2
step all { UPDATE p SET x = x + 10; }
step q { SELECT id, f, t, x FROM p ORDER BY id, f; }
step h { SELECT count(*) FROM p FOR SYSTEM_TIME ALL; }

permutation b1 u2 all u3 c1 q h
```

Erwartet: `u3` wartet nicht. Danach fünf Zeilen mit `x` = 10, 10, 11, 10 und 11, insgesamt zwölf Versionen: fünf aktuelle, zwei alte von Sitzung 1 und fünf alte von Sitzung 2.

Die vorhandenen Tests bestehen beim Entwickler. Zu diesem Thema gehören `statement-undo.spec`, `statement-undo-effects.spec` und `contrib/postgres_fdw/specs/direct_modify_restart.spec`. Wiederhole sie nicht nur, sondern suche Fälle, die ihnen fehlen:

```bash
make -C src/test/regress check
make -C src/test/isolation check
make -C contrib/postgres_fdw check
```

## Aufgabe 1: Feste Reihenfolge und Zurücknehmen vor dem Warten

**Das muss gelten.** Alle Regeln aus Aufgabe 1 in `GEMINI-RUNDE-7.md` gelten weiter: Das Ergebnis ist dasselbe, als wäre der ganze Befehl erst nach der anderen Transaktion gestartet, oder er endet mit einem Fehler, und nichts von ihm bleibt. Alles, was zur Transaktion gehört, geschieht genau einmal. Dazu kommt:

- Die Reihenfolge ändert nur, wann ein Befehl welche Zeile sperrt, nie das Ergebnis.
- Ein Befehl nimmt sich nur zurück, wenn er sonst wirklich warten müsste.
- Zwei Transaktionen aus je einem einzelnen Befehl (`UPDATE`, `DELETE` oder `MERGE`) auf derselben Tabelle mit Primärschlüssel verklemmen sich nicht, außer in den Fällen unter „Bekannt“.
- Tabellen ohne Periode sind nicht betroffen.

**So arbeitet der Code.** `ExecLockTargetRows` liest die Zielzeilen aus dem Plan, sortiert sie nach Tabelle und Primärschlüssel (`GetTargetRowOrder`, `target_row_cmp`) und sperrt sie dann. Es sortiert jeweils so viele Zeilen, wie in `work_mem` passen. Ohne Primärschlüssel zählt der Speicherort. `ExecUndoBeforeWait` läuft vor jeder Änderung einer vorhandenen Zeile. Hat der Befehl schon etwas geändert und ist die Zeile von einer anderen Transaktion gesperrt, startet er sofort neu. Alles steht in `nodeModifyTable.c`.

Fragen, als Startpunkte und nicht als Grenzen:

1. **Gleiche Zeilen:** Sperrt der neue Code dieselben Zeilen wie vorher, auch wenn der Plan eine Zeile mehrfach liefert, bei `MERGE` mit `NOT MATCHED` und `NOT MATCHED BY SOURCE`, bei Partitionen, Unterpartitionen und Vererbung?
2. **Schlüssel lesen:** Er liest die Schlüsselspalten mit `SnapshotAny`. Kann die Zeile an dieser Stelle fehlen, eine andere sein oder andere Schlüssel haben? Denke an `VACUUM`, HOT, `VACUUM FULL`, eigene frühere Änderungen und Tabellen mit anderer Spaltenreihenfolge je Partition. Kann `failed to fetch tuple to be locked` im normalen Gebrauch auftreten?
3. **Schlüsseltypen:** Bereichstypen, `text` mit nichtdeterministischer Kollation, lange Werte in TOAST, Domänen, zusammengesetzte und eigene Typen, eigene Operatorklassen, aufschiebbare und mit `INCLUDE` erweiterte Schlüssel. Ist der Vergleich immer eine gültige Ordnung? Welche Funktionen laufen dabei, mit wessen Rechten, und können sie SQL ausführen?
4. **Speicher:** Lebensdauer der kopierten Schlüssel, der Slots und der Kontexte bei Fehlern, beim vorzeitigen Ende und bei sehr vielen Zeilen mit `work_mem = '64kB'`. Der Rückgabe-Slot (`ExecGetReturningSlot`) wird mitbenutzt: Kann noch jemand anders seinen Inhalt brauchen, besonders bei `MERGE` und `RETURNING OLD`?
5. **Zurücknehmen vor dem Warten:** Stimmt jede Bedingung am Anfang von `ExecUndoBeforeWait`? Wird mit der richtigen Stärke gesperrt, wenn `UPDATE` in Wahrheit die Partition wechselt, ein Trigger Schlüsselspalten ändert oder `FOR PORTION OF` Restzeilen schreibt? Hier wird eine Sperre genommen, bevor `BEFORE`-Trigger laufen. Ändert das etwas?
6. **Zu oft oder zu selten:** Nimmt sich ein Befehl zurück, obwohl er nicht hätte warten müssen, etwa bei `FOR KEY SHARE` durch Fremdschlüssel, eigenen Sperren aus äußeren Transaktionen oder Savepoints, Multixacts oder Sperren abgebrochener Transaktionen? Verbraucht das die 20 erlaubten Versuche, sodass ein Befehl jetzt mit `40001` scheitert, der vorher durchlief?
7. **Doppelte Wirkung:** Der Rücksprung geschieht mitten in `ExecModifyTable` und `ExecMergeMatched`. Bleibt dabei etwas stehen, etwa Slots, `mt_first_slot`, der Stand von `MERGE`, Transition Tables oder gesammelte alte Versionen?
8. **Übrige Verklemmungen:** Suche Verklemmungen zwischen zwei einzelnen Befehlen, die nicht unter „Bekannt“ stehen: über mehrere Partitionen oder Kinder, mit Fremdschlüsseln, mit `SELECT ... FOR UPDATE ORDER BY`, mit Schlüsselindex und Restzeilen, mit mehr Zeilen, als in `work_mem` passen.
9. **Warten:** Verhalten sich `lock_timeout`, `statement_timeout` und `pg_cancel_backend` beim Warten nach dem Zurücknehmen richtig? Kann ein Befehl dauerhaft benachteiligt werden?
10. **Systemzeit:** Der Befehl wartet jetzt an anderer Stelle. Passt seine Systemzeit danach weiter zur Reihenfolge der Commits, auch mit `TIME CONFLICT ADJUST`?

## Aufgabe 2: Korrekturen aus Runde 7

Lies `git show 8bbf6ff9 5e41547d f8b1b75f`. Führe deine Abläufe R7-1 bis R7-12 noch einmal aus. Prüfe für jede Korrektur drei Dinge: Ist sie vollständig? Gibt es dasselbe Muster an anderer Stelle? Schafft sie einen neuen Fehler?

| Befund | Was geändert wurde |
| --- | --- |
| R7-1 | Hat die Tabelle `BEFORE`-Trigger je Befehl, laufen sie vor dem Vorabsperren (`HasBeforeStatementTriggers`). Die Sperren gehen dann bei einem weiteren Neustart verloren. |
| R7-2 | Vor jedem Neustart prüft `ExecCheckRestartPlan`, ob sich Rollen (nur bei Tabellen mit RLS), Funktionen oder Typen des Plans geändert haben. Dann kommt `40001`. |
| R7-3 | `standard_ExecutorRun` schreibt gesammelte alte Versionen, bevor es läuft. |
| R7-4 | Direkte Änderungen an Fremdtabellen setzen `es_no_undo` vor dem Senden. |
| R7-5 | Nach 20 zurückgenommenen Versuchen endet der Befehl mit `40001` (`MAX_UNDONE_ATTEMPTS`). |
| R7-6 | Die zweite Zeile wird nicht mehr vorausgelesen, wenn der Befehl `VOLATILE`-Funktionen enthält oder wenn er veränderliche `STABLE`-Funktionen enthält und die Tabelle Zeilentrigger hat (`sourceVolatility`). `now()` und Verwandte zählen nicht dazu. Der Befehl ist dann von Anfang an geschützt. |
| R7-7 | Jeder Versuch hat einen eigenen `ResourceOwner` (`ExecInitRestart`, `ExecBeginAttempt`, `ExecPrepareNextAttempt`, `ExecEndAttempt`). |
| R7-8 | Die Systemzeit wird beim Zurücknehmen zurückgesetzt (`RestoreSystemTime`), außer sie wurde schon gezeigt. |
| R7-9 | `ON OVERLAP` schützt sich vor Triggern der wirklichen Partition und vor flüchtigen Funktionen in `CHECK` und RLS. |
| R7-10 | Unbekannte Werte für die Art der Änderung werden beim Import abgelehnt und von `pg_check_versioning()` gemeldet. |
| R7-11 | Tabellen ohne Periode nehmen den unveränderten Weg (`mayRestart`). Bei Tabellen mit Periode prüft `RETURN QUERY` den Ergebnistyp vor der Ausführung. |
| R7-12 | `pg_stat_statements` zählt zurückgenommene Versuche nicht. |

Nicht geändert wurde die andere Hälfte von R7-10. Doppelte Löschzeilen entstehen auch ohne Import: Zeile 2 löschen, Zeile 1 in 2 umbenennen und wieder löschen, alles in einer Transaktion mit `ON DELETE ADD EXTRA ROW`. Beide Löschungen haben dann denselben Schlüssel und dieselbe Zeit.

Besondere Fragen:

1. **Alter Plan:** Was kann sich außer Rollen, Funktionen und Typen noch zwischen zwei Versuchen ändern, ohne dass eine Tabellensperre es verhindert? Denke an Rechte auf Funktionen und Schemas, Operatoren, Policies, Einstellungen (`row_security`, `search_path`, `role`) und Funktionen, die nur mittelbar aufgerufen werden. Reicht der Ring mit 64 Einträgen, und was geschieht, wenn er überläuft?
2. **ResourceOwner:** Wird jeder Versuch in jedem Fall sauber beendet, auch bei Fehlern, Cursorn, verschachtelten Befehlen und Prozeduren mit `COMMIT`? Behält der letzte Versuch alle Sperren bis zum Ende der Transaktion? Geht eine Sperre verloren, die ein früherer Befehl schon hatte?
3. **Flüchtigkeit:** Welche Funktionen sieht `contain_changing_functions` nicht, etwa in Triggern, Policies, Generierungsausdrücken, Domänen oder Operatoren? Kann dadurch weiter eine zu früh berechnete zweite Zeile falsch sein? Stimmt die Ausnahme für `now()` und Verwandte?
4. **Systemzeit:** Kann die zurückgesetzte Zeit vor einer Zeit liegen, die schon in einer Zeile steht oder die jemand gelesen hat?
5. **Grenze von 20:** Trifft sie Befehle, die ohne sie bald fertig geworden wären? Wie oft kommt sie in deinem Lasttest vor?

## Aufgabe 3: Zusammenspiel

Lasse den Befehl jedes Mal erst nach eigenen Änderungen auf eine gesperrte Zeile treffen. Führe jeden Fall zweimal aus, einmal mit `COMMIT` und einmal mit `ROLLBACK` der anderen Sitzung:

1. Tabelle mit `BEFORE`-Trigger je Befehl und drei Sitzungen, sodass der Befehl mehrmals neu startet.
2. `TIME CONFLICT ADJUST`, wenn die Transaktion ihre Systemzeit schon benutzt hat und wenn nicht.
3. `MERGE` über mehrere Partitionen mit `UPDATE`, `DELETE`, `DO NOTHING` und `INSERT`, mit `RETURNING merge_action()` sowie alten und neuen Werten.
4. Ein Kind ist eine Fremdtabelle (`postgres_fdw`), die lokale Zeile ist gesperrt.
5. Eine `VOLATILE`-Funktion mit SQL wird erst bei einer späteren Zeile aufgerufen.
6. Während des Wartens ändert eine dritte Sitzung eine Rolle, ersetzt eine Funktion, hängt eine Partition ab oder legt einen Index an.
7. Trigger oder Funktionen, die selbst solche Befehle auf derselben Tabelle ausführen.

## Aufgabe 4: Zufallstest und Last

1. **Dein Zufallstest aus Runde 7 mit Vergleich je Tag,** mit allen Prüfungen aus Aufgabe 4 in `GEMINI-RUNDE-7.md`. Ergänze: Die Zeilen liegen anders in der Tabelle, als ihr Schlüssel es vorgibt, und die Befehle benutzen verschiedene Pläne (`enable_seqscan`, `enable_indexscan`, `enable_hashjoin` wechseln je Sitzung). Mische Befehle mit `VOLATILE`-Funktionen, `BEFORE`-Trigger je Befehl und je Zeile sowie Abbrüche durch `lock_timeout` dazu. Zähle, wie oft Befehle zurückgenommen wurden, und zeige mit einem absichtlichen Fehler, dass deine Prüfung ihn findet.
2. **Verklemmungen zählen.** Zwölf Sitzungen führen Transaktionen aus je einem einzelnen Befehl aus, `UPDATE`, `DELETE` und `MERGE` gemischt, auf zwei bis drei von wenigen Schlüsseln, mit `deadlock_timeout` 1 s. Zähle `40P01`, `40001` und Transaktionen je Sekunde. Kläre für jede Verklemmung aus dem Server-Log, ob sie unter „Bekannt“ fällt. Wenn du kannst, vergleiche mit einem zweiten Bau von `f8b1b75f`.
3. **Lastskript aus Runde 3.** Lücken, Überlappungen und Meldungen müssen überall 0 sein. Mit Debug-Build dauert es einige Minuten. Abbrüche mit `40001` und `40P01` sind normal.

   ```bash
   awk '/^#!\/bin\/bash/{p=1} p&&/^```/{exit} p' GEMINI-RUNDE-3.md > befunde/runde-8/last.sh
   PATH="$INST/bin:$PATH" bash befunde/runde-8/last.sh 5589
   ```

4. Suche danach in `/tmp/review8.log` nach `TRAP`, `PANIC`, `WARNING`, `terminated by signal` und `XX000`. Die Warnung `system time adjusted to` gehört zu `TIME CONFLICT ADJUST` und ist normal.

## Bekannt: kein Befund

Zur Reihenfolge:

- **Übrige Verklemmungen:** Sie bleiben möglich, wenn eine Transaktion vorher schon andere Zeilen gesperrt hat, wenn der Primärschlüssel fehlt, bei `INSERT ... ON OVERLAP`, wenn Funktionen im Befehl SQL ausführen, und wenn die Zeilen nicht auf einmal in `work_mem` passen.
- **Tempo:** Streiten viele Sitzungen ohne `MERGE` um dieselben Zeilen, ist es rund 12 % langsamer als vorher.
- **Früheres `40001`:** Ruft ein Befehl eine Funktion mit SQL erst bei späteren Zeilen auf, kann er schon mit `40001` enden, wenn er nur warten müsste.
- **Umsonst zurückgenommen:** Rollt die andere Transaktion zurück, wäre das Zurücknehmen nicht nötig gewesen.

Zu den Korrekturen aus Runde 7:

- **Tempo:** Ändert ein Befehl eine einzelne Zeile und ruft dabei eine `VOLATILE`-Funktion auf, ist er rund 50 % langsamer.
- **Reihenfolge von Fehlern:** Ohne veränderliche Funktionen wird die zweite Zeile weiter vorausgelesen. Scheitern mehrere Zeilen, kann ein anderer Fehler zuerst kommen als im unveränderten PostgreSQL.
- **`ON OVERLAP` unter Dauerlast** kann nach 20 Versuchen mit `40001` enden.
- **Rollen:** Bei Tabellen mit RLS genügt die Änderung irgendeiner Rolle für `40001`.
- **`auto_explain`** schreibt jeden Versuch ins Log.
- **`ROLLBACK TO SAVEPOINT`** durch den Benutzer setzt eine angepasste Systemzeit nicht zurück.

Ältere Punkte: „Bekannt“ in `GEMINI-RUNDE-3.md` bis `GEMINI-RUNDE-7.md`, „Neue bekannte Lücken“ in `GEMINI-RUNDE-2.md` und „Bekannte Lücken“ der Teile in `GEMINI-RUNDE-1.md`. Nicht mehr gültig sind drei Aussagen aus Runde 7: Eine Funktion mit SQL in `WHERE` oder `SET` verhindert den Neustart nicht mehr. Eine feste Reihenfolge beim Sperren gibt es jetzt. Advisory Locks und Tabellensperren aus zurückgenommenen Versuchen werden frei, soweit sie nur bis zum Ende der Transaktion gelten.

Melde einen dieser Punkte nur, wenn die Folgen schlimmer sind als beschrieben.

## So berichtest du

`befunde/runde-8/bericht.md` hat diesen Aufbau:

1. **Urteil** in einer Zeile: keine Befunde, Befunde ohne Datenverlust, oder Befunde mit Datenverlust oder Rechteproblem.
2. **Stand:** geprüfter Commit und ob du gebaut und getestet hast.
3. **Befunde**, die schwersten zuerst, jeweils so:

```
### R8-<Nummer>: <ein Satz, was falsch ist>
- Schwere: kritisch | hoch | mittel | niedrig
- Herkunft: Sperrreihenfolge | Korrektur aus Runde 7 | älter | unklar
- Stelle: <Datei:Zeile, Funktion>
- Nachweis: ausgeführt | nur gelesen
- Ablauf: <SQL, Skript oder Spec, alle Sitzungen, vollständig im Bericht>
- Erwartet: <Ergebnis nach den Regeln>
- Tatsächlich: <Ergebnis oder Fehlermeldung>
- Ursache: <warum der Code das tut>
- Sicherheit der Aussage: hoch | mittel | niedrig
```

4. **Antworten** auf jede Frage der Aufgaben 1 und 2, kurz, mit der gelesenen Stelle oder dem ausgeführten Ablauf. Dazu eine Zeile für jeden Ablauf R7-1 bis R7-12: behoben oder nicht.
5. **Zusammenspiel:** Ergebnis je Fall aus Aufgabe 3.
6. **Zufallstest und Last:** Zahl der Transaktionen, der zurückgenommenen Befehle und der Verklemmungen, Abweichungen und die Ausgabe des Lastskripts.
7. **Empfehlung:** Soll der Versuch mit der festen Reihenfolge in den Hauptstand? Ja, nein oder erst nach Korrekturen. Höchstens fünf Sätze.
8. **Nicht geprüft:** alles, was offen blieb.

| Schwere | Bedeutung |
| --- | --- |
| kritisch | stiller Datenverlust, falsche Ergebnisse ohne Fehler, umgangene Rechte |
| hoch | Absturz, Verklemmung, Dump oder Replikation bricht im normalen Gebrauch |
| mittel | unnötiger Fehler oder falsches Verhalten in seltenen Fällen |
| niedrig | falsche Meldung, Dokumentation weicht ab |

Die letzte Zeile lautet `Bericht abgeschlossen`. Schreibe Abläufe vollständig in den Bericht, denn nur diese eine Datei wird weitergegeben.
