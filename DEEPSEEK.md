# Vollprüfung: Bitemporale Erweiterung für PostgreSQL 19

Du prüfst fremden Code. Du suchst Fehler und meldest sie. Du änderst nichts.

Dieser Branch enthält PostgreSQL 19 (`REL_19_STABLE`) mit einer Erweiterung im Kern: Gültigkeitszeiten (`PERIOD FOR`, `FOR PORTION OF`), Systemversionierung mit History-Tabellen, Zeitreisen, temporale Joins, eigene Rechte für alte Versionen und deren Löschung. Gegenüber PostgreSQL sind das rund 91.000 neue Zeilen in 344 Dateien, Tests und Dokumentation eingeschlossen.

Ein KI-Modell hat den Code geschrieben. Ein zweites hat ihn in vier Runden geprüft und dabei 29 bestätigte Fehler gefunden, zuletzt noch vier. Danach kam eine größere Änderung dazu, die noch niemand geprüft hat: Befehle beginnen nach gleichzeitigen Änderungen von selbst neu (Teil 1). Du bist eine unabhängige Prüfung. Zwei Fragen sind offen:

1. Welche Fehler haben die beiden anderen übersehen?
2. Wie weit ist das Ergebnis von Db2, MariaDB und SQL Server entfernt?

## Regeln für dich

1. **Nur Befunde.** Ändere keine vorhandene Datei, committe nichts, öffne keinen Pull Request und kein Issue. Schreiben darfst du nur in den Ordner `befunde/deepseek/` im Checkout, in die Installationsordner `$HOME/pg-deepseek*` und nach `/tmp`. Dateien, die beim Bauen und Testen entstehen, sind erlaubt.
2. **Erst selbst suchen.** Lies `GEMINI-RUNDE-2.md` bis `GEMINI-RUNDE-4.md` und vorhandene Berichte in `befunde/` erst für Teil 13. Sie verraten, wo schon Fehler gefunden wurden, und lenken deinen Blick. Ausnahme sind die beiden Skripte, die Teil 12 daraus holt.
3. **Belege statt Vermutungen.** Jeder Befund nennt Datei und Zeile und den Weg, auf dem der Fehler eintritt. Führe wenn möglich einen Testfall aus und schreibe, ob du ihn ausgeführt oder den Code nur gelesen hast.
4. **Nichts erfinden.** Findest du in einem Teil keinen Fehler, schreibe das und nenne, was du geprüft hast.
5. **Bekannte Lücken sind keine Befunde.** Melde sie nur, wenn die Folgen schlimmer sind als beschrieben.
6. **Vorhandenen PostgreSQL-Code** prüfst du nur dort, wo die Erweiterung ihn ändert oder sich auf ihn verlässt.
7. **Stil und Benennung** interessieren nicht. Es geht um falsche Ergebnisse, verlorene Daten, umgangene Rechte, Abstürze und Verklemmungen.
8. **Beende nur Server und Prozesse, die du selbst gestartet hast**, immer über deren Datenverzeichnis oder Prozessnummer.
9. **Ohne Rückfragen.** Arbeite alle Teile nacheinander ab.

## Ablauf

1. Sieh nach, welche Berichte `befunde/deepseek/teil-1.md` bis `teil-13.md` schon mit der Zeile `Teil abgeschlossen` enden. Beginne mit dem ersten, der fehlt.
2. Baue einmal und starte den eigenen Server.
3. Bearbeite die Teile in der Reihenfolge der Tabelle unten. Schreibe jeden Bericht sofort, erst dann beginne den nächsten Teil.
4. Schreibe zum Schluss `befunde/deepseek/gesamt.md` und gib diesen Bericht auch als Antwort aus.

Reicht eine Sitzung nicht, nenne den letzten fertigen Teil. Kürze keinen Teil, nur um alle zu schaffen.

## Der Stand

Basis ist der PostgreSQL-Commit `ca30c04b`. Geprüft wird `298688ba`, der Endstand von `bitemporal/review-fixes`. Dieser Branch enthält genau diesen Code und dazu nur die Aufträge. Kontrolliere das zuerst:

```bash
git merge-base --is-ancestor 298688ba HEAD && git diff --stat 298688ba HEAD
```

Erwartet: genau `DEEPSEEK.md` und `GEMINI-RUNDE-1.md` bis `GEMINI-RUNDE-4.md`. Kommt ein Fehler oder mehr, führe `git pull --ff-only` aus. Hilft das nicht, brich ab und melde es.

## Die Teile

Die Teile 1 bis 9 stehen in `GEMINI-RUNDE-1.md` unter derselben Nummer, mit den Regeln, die gelten müssen, den Stellen im Code, den Fragen, den vorhandenen Tests und den bekannten Lücken. Auch die Begriffe stehen dort. Alles andere in jener Datei ist überholt, dafür gilt dieser Auftrag. Die Fragen sind Startpunkte, keine Grenzen.

Prüfe immer den Endstand. Die Bereiche zeigen nur, welche Änderung zu welchem Teil gehört.

| Reihenfolge | Teil | Inhalt | Änderung ansehen |
| --- | --- | --- | --- |
| 1 | 1 | Gleichzeitige Änderungen | `git show 02a511ce 63864c61 36e1d05d 1e928db1 cd2af737 9ad03165`, **neu:** `git show 762c206a 7820a229` |
| 2 | 2 | Rechte und Löschen | `git diff a0eb9af2 c0dba44f`, `git show 74143db7 082d5c81 1ea1c422 9c0b1bbe c82ad1d6` |
| 3 | 3 | Schreiben der History | `git diff 7cbe5430 5c86d95c`, `git show 2d55992c 4d09b19b b72d0d16 9a15dd16 762c206a` |
| 4 | 4 | Dump, Upgrade, Replikation | `git diff c0dba44f 943c4cfb`, `git show 1a411e29 f46b22f4 31bd95d3 16e19a83` |
| 5 | 5 | Fristen und Partitionen der History | `git diff 9164b682 5491bd47`, `git show af662a68` |
| 6 | 6 | Perioden und Constraints | `git diff 1e928db1 7cbe5430`, `git diff 9a15dd16 62b9909f`, `git show 3c9d4c1b` |
| 7 | 7 | Zeitabschnitte ändern und einpassen | `git diff ca30c04b 1e928db1` |
| 8 | 8 | Zeitreisen | `git diff 5c86d95c a0eb9af2` |
| 9 | 9 | Temporale Joins und Aggregation | `git diff 943c4cfb 9164b682` |
| 10 | 10 | PostgreSQL ohne die Erweiterung | siehe unten |
| 11 | 11 | Vergleich mit anderen Datenbanken | siehe unten |
| 12 | 12 | Zusammenspiel, Last und Absturz | siehe unten |
| 13 | 13 | Gegenprobe zu den alten Befunden | siehe unten |

### Was seit `GEMINI-RUNDE-1.md` anders ist

**Zu Teil 1: Neustart eines Befehls.** Dieser Abschnitt ersetzt die alte Regel aus `GEMINI-RUNDE-1.md`, nach der jede gleichzeitige Änderung den Fehler `40001` auslöst. Prüfe ihn am gründlichsten, er ist neu.

- Die Regel gilt für `FOR PORTION OF`, für `ON OVERLAP REPLACE` und `FILL` und für jedes `UPDATE`, `DELETE` und `MERGE` auf Tabellen mit Periode. Alle anderen Tabellen, auch versionierte ohne Periode, verhalten sich wie im unveränderten PostgreSQL.
- In `READ COMMITTED` beginnt ein Befehl, der auf eine gleichzeitig geänderte Zeile trifft, mit einem neuen Snapshot von vorn. Das Ergebnis muss dasselbe sein, als wäre der Befehl erst nach der anderen Transaktion gestartet.
- Ein Neustart ist nur erlaubt, solange der Befehl noch nichts bewirkt hat. Der Fehler `40001` bleibt deshalb: wenn der Befehl schon eine Zeile geändert hat, wenn eine Funktion oder ein Trigger schon SQL ausgeführt hat, bei änderndem `WITH`, `WHERE CURRENT OF`, Regeln, SQL-Funktionen, Aktionen von Fremdschlüsseln, `ERASE` und den Befehlen für die History, sowie immer in `REPEATABLE READ` und `SERIALIZABLE`.
- Ist die Systemzeit der Transaktion noch unbenutzt, nimmt sie bei einem Zeitkonflikt eine neue. Wurde sie benutzt, auch durch `pg_system_time()`, bleibt sie, und es kommt `40001` (oder die Anpassung mit `ADJUST`).
- Fragen: Kann eine Wirkung doppelt eintreten oder verloren gehen (Zeilen, Trigger, `RETURNING`, Zeilenzahl, `COPY`-Ausgabe, Sequenzen, Meldungen, Advisory Locks, Fremdtabellen)? Sieht ein Neustart wirklich alles Neue, auch Parameter, Unterabfragen, Partitionen und InitPlans? Kann ein Befehl endlos neu beginnen? Bleiben Snapshots, Speicher oder Sperren übrig? Kann eine schon gespeicherte oder schon gelesene Systemzeit nachträglich erneuert werden, auch über Savepoints, Cursor und Parallelarbeiter?
- Code: `ExecRequestRestart`, `ExecRestartFlag` (`execMain.c`), die Konfliktstellen in `nodeModifyTable.c`, `GetTupleForTrigger` (`trigger.c`), `ProcessQuery` (`pquery.c`), `_SPI_pquery` (`spi.c`), `systime.c`, `execVersioning.c`. Tests: `statement-restart.spec` und die geänderten erwarteten Ausgaben in `src/test/isolation/expected/`.

**Zu Teil 2**

- Für das direkte Lesen der History-Tabelle genügt `SELECT HISTORY`. `SELECT` ist nur für `SELECT ... FOR SYSTEM_TIME` zusätzlich nötig. Maßgeblich ist die Dokumentation in `ddl.sgml`.
- Der Eigentümer kann die alten Versionen seiner Tabelle immer lesen, auch nach `REVOKE SELECT HISTORY`. Dabei kommt eine Warnung, bei `REVOKE ALL` bewusst keine.

**Zu Teil 3: `TIME CONFLICT ADJUST`.** Hier gab es die meisten Fehler, prüfe es besonders gründlich.

- Muss eine Transaktion ihre Systemzeit anpassen, beginnt eine neue Zeile immer genau dann, wenn die Zeile endet, die sie ersetzt.
- Geht das nicht mehr, kommt trotz `ADJUST` der Fehler `40001`. Absicht ist das, wenn ein Befehl mehrere Teile derselben Zeile ersetzt und erst ein späterer Teil den Konflikt hat, wenn ein Trigger eingreift und wenn der Konflikt erst nach dem Speichern der Zeile auffällt.
- Angepasst wird erst, wenn die neue Zeile alle Constraints und Policies bestanden hat. Eine abgelehnte Zeile ändert die Systemzeit nicht und löst keine Warnung aus. Dieser Teil (`9a15dd16`) und die Erneuerung der Systemzeit (`762c206a`) wurden noch von niemand anderem geprüft.

**Weitere bekannte Lücken**

- `ON OVERLAP FILL` unterhalb von `SERIALIZABLE`: Löscht eine andere Sitzung dieselbe Portion, nachdem `FILL` gelaufen ist, aber bevor es festgeschrieben ist, übersieht sie die neuen Zeilen.
- `AS OF` auf einen Zeitpunkt der letzten Augenblicke kann sich noch ändern, bis alle früher begonnenen Transaktionen fertig sind. `pg_system_time_horizon()` nennt den letzten endgültigen Zeitpunkt.
- `CREATE TABLE ... WITH SYSTEM VERSIONING AS SELECT` gibt es nicht.
- Flüchtige Funktionen in `SET` und `WHERE` sehen alte Versionen desselben Befehls noch nicht. Trigger und `RETURNING` sehen sie.
- `DELETE` und danach `INSERT` als zwei Befehle: Wird die Systemzeit dazwischen angepasst, zeigt die History für die Zeit dazwischen keine Zeile.
- Ändert eine Transaktion eine Zeile zweimal und wird die Systemzeit dazwischen angepasst, behält die Zeile bei einem gewöhnlichen `UPDATE` die frühere Systemzeit.
- Eine ältere `REPEATABLE READ`-Transaktion, die `<name>_history` direkt liest, findet Zeilen nicht, die die Wartung inzwischen verschoben hat. Mit `FOR SYSTEM_TIME` findet sie sie.
- `pg_maintain_history()` in einer Transaktion, die die Tabelle oder ihre History schon benutzt hat, kann sich verklemmen (40P01).
- `REPLICA IDENTITY USING INDEX` hat für die History keine Entsprechung. Nach `DETACH PARTITION` kann `FULL` stehen bleiben, wenn die History gerade gesperrt ist.
- Autovacuum löscht bei Höchstfristen ab einem Tag tageweise. Nur `pg_maintain_history()` ist genau.
- `pg_dump` und `pg_upgrade` können Server mit einem Zwischenstand der Pakete P4a bis P9 nicht sichern.
- Prüft ein temporaler Fremdschlüssel gegen Elternzeilen, die gerade geteilt werden, ist nach zehn Wiederholungen ein falscher Fehler `23503` theoretisch möglich.
- `UPDATE` mit `BEFORE ROW`-Trigger auf versionierten Tabellen ist etwa 7 bis 14 % langsamer als vor den Korrekturen.
- Die erste Synchronisation eines Abonnenten kann nach dessen Absturz hängen. Dieser Code ist unverändertes PostgreSQL.

## Bauen

Nötig sind ein C-Compiler, `make`, `bison`, `flex`, `perl` und für die TAP-Tests das Perl-Modul `IPC::Run`. PostgreSQL läuft nicht als `root`, nimm einen normalen Benutzer. Liegt schon ein Checkout vor, entfällt der erste Befehl, `make clean` ist dann Pflicht.

```bash
git clone --depth 150 --branch bitemporal/review-deepseek https://github.com/rpx99/postgres bitemporal-review-deepseek
cd bitemporal-review-deepseek
export NEU="$HOME/pg-deepseek"
./configure --prefix="$NEU" --enable-cassert --enable-debug \
    --enable-tap-tests --enable-injection-points --without-icu --without-readline
make -s clean
make -s -j"$(nproc)" world-bin
make -s install-world-bin
mkdir -p befunde/deepseek
```

Kannst du nicht bauen, lies nur und sage das am Anfang jedes Berichts.

Eigener Server und eigene Abläufe mit mehreren Sitzungen:

```bash
"$NEU/bin/initdb" -A trust -D /tmp/deepseek-neu
"$NEU/bin/pg_ctl" -w -D /tmp/deepseek-neu -o "-p 5576 -k /tmp -c listen_addresses=" -l /tmp/deepseek-neu.log start
"$NEU/bin/psql" -h /tmp -p 5576 -d postgres
src/test/isolation/isolationtester "host=/tmp port=5576 dbname=postgres" < befunde/deepseek/probe.spec
```

Ein Beispiel für `probe.spec` steht in `GEMINI-RUNDE-1.md`. Vorlagen liegen in `src/test/isolation/specs/`.

Die vorhandenen Tests bestehen beim Entwickler. Wiederhole sie nicht nur, sondern suche Fälle, die ihnen fehlen:

```bash
make -C src/test/regress check
make -C src/test/isolation check
make -C src/bin/pg_dump check PROVE_TESTS=t/012_system_versioning.pl
```

## Teil 10: PostgreSQL ohne die Erweiterung

**Das muss gelten:** Wer die Erweiterung nicht benutzt, merkt nichts von ihr. Tabellen ohne Periode und ohne Versionierung behalten Ergebnis, Plan, Fehlermeldungen, Sperren und Geschwindigkeit.

Baue dafür beide Stände ohne `--enable-cassert`, sonst sind Messungen wertlos:

```bash
git worktree add --detach /tmp/deepseek-basis-src ca30c04b
git worktree add --detach /tmp/deepseek-schnell-src 298688ba
for s in basis schnell; do
  (cd /tmp/deepseek-$s-src && ./configure --prefix="$HOME/pg-deepseek-$s" --without-icu --without-readline \
    && make -s -j"$(nproc)" && make -s install && make -s -C contrib/btree_gist install)
done
```

1. Miss beide Stände mit gewöhnlichen Tabellen: `pgbench` mit einer und mit mehreren Sitzungen, `COPY` in eine große Tabelle, ein `UPDATE` über viele Zeilen und Abfragen, die vor allem planen. Wechsle die Stände ab, wiederhole jede Messung mindestens fünfmal und gib Median und Streuung an. Unterschiede innerhalb der Streuung sind kein Befund.
2. Miss auf dem neuen Stand, was Versionierung kostet: `INSERT`, `UPDATE` und `DELETE` mit und ohne `WITH SYSTEM VERSIONING`, dazu `AS OF` bei wenigen und bei sehr vielen alten Versionen je Zeile.
3. Verändern neue Schlüsselwörter, neue Spalten in Katalogen oder geänderte Funktionen vorhandenes SQL, Erweiterungen oder Clientprogramme? Prüfe die Änderungen in `src/include/parser/kwlist.h` und `src/include/catalog/`.
4. Welche vorhandenen Tests hat die Erweiterung geändert, und ist jede Änderung gerechtfertigt? Zeige sie mit `git diff ca30c04b 298688ba --diff-filter=M -- 'src/test/*/expected/*' 'contrib/*/expected/*'`.
5. Geht `pg_upgrade` von einem gewöhnlichen Server des Stands `ca30c04b` auf den neuen Stand?

## Teil 11: Vergleich mit anderen Datenbanken

Vergleiche mit Db2 (LUW und z/OS), MariaDB und SQL Server. Oracle, SAP HANA und Teradata kannst du ergänzen. Grundlage ist die Dokumentation der Hersteller, mit Link und Version je Aussage. Hast du keinen Netzzugang, schreibe das und kennzeichne jede Aussage als Wissen ohne Beleg. Läuft MariaDB bei dir, führe die Fälle dort wirklich aus.

1. **Funktionen.** Eine Tabelle mit diesen Zeilen: Gültigkeitszeit, Systemzeit, beides zusammen, Schlüssel ohne Überlappung, temporaler Fremdschlüssel, Teiländerung, Zeitreise je Abfrage und je Sitzung, Schemaänderung bei laufender Versionierung, Aufbewahrungsfristen, Rechte für alte Versionen, Sicherung und Upgrade, Replikation. Je System: ja, nein, eingeschränkt oder nicht belegt.
2. **Verhalten.** Wo weicht unser Verhalten bei gleicher Syntax oder gleichem Zweck ab? Denke an die Systemzeit innerhalb einer Transaktion, Konflikte gleichzeitiger Transaktionen, mehrere Änderungen derselben Zeile, `NULL` und offene Enden, Grenzen von `BETWEEN` und `FROM ... TO`, Zeitzonen und Schemaänderungen. Welche Abweichung würde jemanden überraschen, der von dort kommt?
3. **Was fehlt**, das Anwender dieser Systeme im Betrieb erwarten? Denke auch an Überwachung, Fehlermeldungen, Dokumentation und Werkzeuge.
4. **Reife.** Beurteile getrennt nach Funktionsumfang, Korrektheit, Verhalten unter Last, Betrieb und Dokumentation: gleichauf, dahinter oder nicht beurteilbar, jeweils mit Begründung aus dieser Prüfung. Sei streng. „Nicht beurteilbar“ ist eine gute Antwort, wenn Belege fehlen.

Eine fehlende Funktion ist hier kein Befund, sondern gehört in diese Tabellen. Ein falsches Ergebnis ist ein Befund.

## Teil 12: Zusammenspiel, Last und Absturz

1. **Zusammenspiel.** Suche Fälle, in denen mehrere Teile zugleich wirken, etwa `FOR PORTION OF` auf einer partitionierten, versionierten Tabelle mit Fremdschlüssel, RLS und gleichzeitigem `ERASE`.
2. **Zufallstest gegen ein Modell.** Schreibe ein Programm, das zufällige Befehle auf kleinen Tabellen ausführt und das Ergebnis mit einem einfachen eigenen Modell vergleicht: aktueller Stand, `AS OF` zu jedem früheren Zeitpunkt und beide Zeiten zusammen. Das Modell darf nichts aus dem Code der Erweiterung übernehmen. Beziehe Savepoints, Rollback, Partitionswechsel, `MERGE`, `ON OVERLAP` und Schemaänderungen ein. Prüfe mit einem absichtlich falschen Modell, dass das Programm Abweichungen findet.
3. **Last.** Das Skript ändert Tabellen mit mehreren Sitzungen und sucht danach Lücken und Überlappungen. Bei Lücken, Überlappungen und Meldungen muss 0 stehen. Mit Debug-Build dauert das rund fünf Minuten:

   ```bash
   awk '/^#!\/bin\/bash/{p=1} p&&/^```/{exit} p' GEMINI-RUNDE-3.md > befunde/deepseek/last.sh
   PATH="$NEU/bin:$PATH" bash befunde/deepseek/last.sh 5576
   ```

4. **Absturz.** Das Skript bricht einen eigenen Server unter Last mit `SIGKILL` ab, startet neu und prüft jede Version:

   ```bash
   awk '/^#!\/bin\/bash/{p=1} p&&/^```/{exit} p' GEMINI-RUNDE-2.md > befunde/deepseek/absturz.sh
   PATH="$NEU/bin:$PATH" bash befunde/deepseek/absturz.sh 20
   ```

Erweitere beide Skripte um Fälle, die ihnen fehlen. Lies sie vorher.

## Teil 13: Gegenprobe zu den alten Befunden

Jetzt darfst du `GEMINI-RUNDE-2.md` bis `GEMINI-RUNDE-4.md` und alte Berichte in `befunde/` lesen, falls sie vorliegen.

1. Hast du einen bekannten Fehler wiedergefunden, der behoben sein sollte? Das wäre ein schwerer Befund.
2. Sieh dir die Korrekturen seit `5491bd47` an: `git log -p 5491bd47..298688ba`. Ist eine davon unvollständig, oder schafft sie einen neuen Fehler? Das ist in den bisherigen Runden mehrmals vorgekommen.
3. Gibt es dasselbe Muster eines behobenen Fehlers noch an anderer Stelle?

## So berichtest du

Jeder Teilbericht beginnt mit einer Zeile Urteil: keine Befunde, Befunde ohne Datenverlust, oder Befunde mit Datenverlust oder Rechteproblem. Dann der geprüfte Commit und ob du gebaut und getestet hast. Danach die Befunde, die schwersten zuerst:

```
### D<Teil>.<Nummer>: <ein Satz, was falsch ist>
- Schwere: kritisch | hoch | mittel | niedrig
- Stelle: <Datei:Zeile, Funktion>
- Nachweis: ausgeführt | nur gelesen
- Ablauf: <SQL, Skript oder Spec, alle Sitzungen, vollständig im Bericht>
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

Schließe mit einer kurzen Antwort auf jede Frage des Teils und einer Liste dessen, was du nicht geprüft hast. Die letzte Zeile lautet `Teil abgeschlossen`.

`befunde/deepseek/gesamt.md` enthält:

1. das Urteil in einer Zeile,
2. **alle Befunde vollständig**, mit Ablauf, nach Schwere sortiert, denn oft wird nur diese Datei weitergegeben,
3. die Tabellen und die Beurteilung aus Teil 11 und die Messwerte aus Teil 10,
4. deine Antwort in höchstens zehn Sätzen: Was müsste geschehen, bevor du das produktiv einsetzen würdest?
5. was ungeprüft blieb.

Die letzte Zeile lautet `Bericht abgeschlossen`.
