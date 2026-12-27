# Prüfauftrag, Runde 4: Bitemporale Erweiterung für PostgreSQL 19

Du prüfst fremden Code. Du suchst Fehler und meldest sie. Du änderst nichts.

In Runde 3 hast du den Stand `ec80f53d` geprüft und sechs Befunde gemeldet, R3-1 bis R3-6. Alle sechs haben sich bestätigt und sind bearbeitet. Die Korrekturen stammen von einem KI-Modell und wurden noch von niemand anderem geprüft.

Diese Runde ist noch kleiner. Der Schwerpunkt ist eine einzige neue Regel für `TIME CONFLICT ADJUST`:

> Eine neue Zeile beginnt immer genau dann, wenn die Zeile endet, die sie ersetzt. Geht das nicht mehr, bricht der Befehl trotz `ADJUST` mit `40001` ab.

| Commit | Inhalt | Befunde |
| --- | --- | --- |
| `b72d0d16` | Die neue Regel. Die zusätzlichen Versionen gegen Lücken gibt es nicht mehr | R3-1, R3-2, R3-4, R3-5 |
| `16e19a83` | `DETACH PARTITION` wartet nicht mehr auf die gemeinsame History, Dokumentation | R3-3, R3-6 |
| `1c3558d4` | Nur eine feste Reihenfolge in einem Test von `pg_dump` | keiner |

## Regeln für dich

1. **Nur Befunde.** Ändere keine vorhandene Datei, committe nichts, öffne keinen Pull Request und kein Issue. Schreiben darfst du nur in den Ordner `befunde/runde-4/` im Checkout, in den Installationsordner `$HOME/pg-review4`, falls nötig `$HOME/pg-review3`, und nach `/tmp`. Dateien, die beim Bauen und Testen entstehen, sind erlaubt.
2. **Ein einziger Bericht.** Er heißt `befunde/runde-4/bericht.md`. Gib ihn am Ende auch als Antwort aus.
3. **Ohne Rückfragen.** Bearbeite alles in einem Durchgang.
4. **Belege statt Vermutungen.** Jeder Befund nennt Datei und Zeile und den Weg, auf dem der Fehler eintritt. Führe wenn möglich einen Testfall aus und schreibe, ob du ihn ausgeführt oder den Code nur gelesen hast.
5. **Vergleiche mit dem alten Stand `ec80f53d`.** So siehst du, ob ein Fehler neu ist.
6. **Findest du keinen Fehler, schreibe das.** Das ist ein gutes Ergebnis. Nenne, was du geprüft hast. Erfinde nichts. Stil und Benennung interessieren nicht.
7. **Beende nur Server und Prozesse, die du selbst gestartet hast**, immer über deren Datenverzeichnis oder Prozessnummer.
8. Berichte früherer Runden in `befunde/` darfst du lesen und nutzen, aber nicht ändern.

## Der Stand

Geprüft wird `1c3558d4`, der Endstand von `bitemporal/review-fixes`. Dieser Branch enthält genau diesen Code und dazu nur die Aufträge. Kontrolliere das zuerst:

```bash
git merge-base --is-ancestor 1c3558d4 HEAD && git diff --stat 1c3558d4 HEAD
```

Erwartet: genau `GEMINI.md` und `GEMINI-RUNDE-1.md` bis `GEMINI-RUNDE-3.md`. Kommt ein Fehler oder mehr, führe `git pull --ff-only` aus. Hilft das nicht, brich ab und melde es.

Alle Änderungen seit Runde 3 zeigt `git diff ec80f53d 1c3558d4`. Begriffe und Regeln stehen in `GEMINI-RUNDE-1.md`.

## Bekannt: kein Befund

- **`40001` trotz `ADJUST`** ist in diesen Fällen Absicht:
  - Ein Befehl ersetzt mehrere Teile derselben Zeile, und erst bei einem späteren Teil muss die Systemzeit angepasst werden. Das steht so in der Dokumentation.
  - Ein Trigger stellt die Systemzeit während des Ersetzens weiter oder gibt einer Restzeile einen anderen Schlüssel.
- **`REPLICA IDENTITY FULL` bleibt nach `DETACH` stehen**, wenn die History gerade gesperrt ist. Das kostet nur Platz und ist dokumentiert.
- **Ältere Punkte:** alles unter „Neue bekannte Lücken“ in `GEMINI-RUNDE-2.md` und unter „Bekannt“ in `GEMINI-RUNDE-3.md`. Ausnahme: Der Punkt „Constraints doppelt“ aus Runde 3 gilt nicht mehr, denn dieser Code ist weg.

## Bauen

PostgreSQL läuft nicht als `root`. In einem vorhandenen Checkout ist `make clean` Pflicht, weil sich Header geändert haben.

```bash
export NEU="$HOME/pg-review4" ALT="$HOME/pg-review3"
./configure --prefix="$NEU" --enable-cassert --enable-debug \
    --enable-tap-tests --enable-injection-points --without-icu --without-readline
make -s clean
make -s -j"$(nproc)" world-bin
make -s install-world-bin
mkdir -p befunde/runde-4
```

Der alte Stand `ec80f53d` liegt aus Runde 3 meist noch in `$HOME/pg-review3`. Fehlt er, baue ihn:

```bash
if [ ! -x "$ALT/bin/postgres" ]; then
  git worktree add --detach /tmp/pg-alt3 ec80f53d
  (cd /tmp/pg-alt3 && ./configure --prefix="$ALT" --enable-cassert --enable-debug \
      --enable-injection-points --without-icu --without-readline \
    && make -s -j"$(nproc)" world-bin && make -s install-world-bin)
fi
```

Zwei Server mit neuen Datenverzeichnissen, der neue Stand auf Port 5565, der alte auf Port 5567:

```bash
"$NEU/bin/initdb" -A trust -D /tmp/review4-neu
"$NEU/bin/pg_ctl" -w -D /tmp/review4-neu -o "-p 5565 -k /tmp -c listen_addresses=" -l /tmp/review4-neu.log start
"$ALT/bin/initdb" -A trust -D /tmp/review4-alt
"$ALT/bin/pg_ctl" -w -D /tmp/review4-alt -o "-p 5567 -k /tmp -c listen_addresses=" -l /tmp/review4-alt.log start
```

Eigene Abläufe mit mehreren Sitzungen, einmal je Server:

```bash
for p in 5567 5565; do
  src/test/isolation/isolationtester "host=/tmp port=$p dbname=postgres" < befunde/runde-4/probe.spec
done
```

Die vorhandenen Tests bestehen beim Entwickler. Lass nur die passenden laufen und suche Fälle, die ihnen fehlen:

```bash
make -C src/test/isolation check
```

Vorlagen sind `system-versioning-overlap.spec` und `system-versioning-detach.spec` in `src/test/isolation/specs/`.

## Aufgabe 1: Die sechs Befunde nachstellen

Führe deine Abläufe aus `befunde/runde-3/bericht.md` auf beiden Ständen aus. Bei R3-6 genügt der Text in `func-info.sgml`, die Verklemmung selbst bleibt möglich.

Mit der neuen Regel ist bei einem Teil der Abläufe zu R3-1 und beim Ablauf zu R3-5 der Fehler `40001` das richtige Ergebnis.

## Aufgabe 2: Die neue Regel (`b72d0d16`)

**So arbeitet der Code.** `ExecPrepareReplace()` in `nodeModifyTable.c` berechnet nur noch, welche Systemzeit nötig ist. Angepasst wird sie mit `ExecVersioningAdjustTime()` erst, wenn Constraints und Policies geprüft sind. `ExecVersioningCheckReplacement()` in `execVersioning.c` vergleicht danach den Beginn der neuen Zeile mit dem Ende der ersetzten und meldet sonst `40001`. Eine Zeile, die die eigene Transaktion vor der Anpassung geschrieben hat, kommt als Ganzes in die History (Parameter `replace` von `ExecVersioningBeginChange()`).

**Das muss gelten.**

- Solange kein Befehl etwas löscht oder kürzt, geht zu keinem Zeitpunkt der Systemzeit ein Teil des Gültigkeitszeitraums verloren.
- Zu keinem Zeitpunkt gibt es zwei Versionen für denselben Schlüssel und Zeitraum, auch nicht für einen gewöhnlichen `UNIQUE`-Schlüssel.
- Jede Version hat `sys_start < sys_end`.
- Ein `40001` hinterlässt nichts, auch nicht nach `ROLLBACK TO SAVEPOINT`.

Fragen, als Startpunkte und nicht als Grenzen:

1. **Fehlt die Prüfung irgendwo?** Gibt es einen Weg, auf dem eine Zeile eine andere ersetzt und später beginnt, als diese endet, ohne dass `40001` kommt? Denke an Restzeilen, Wechsel der Partition, `MERGE`, `ON CONFLICT DO UPDATE`, `UPDATE FOR PORTION OF`, datenändernde CTEs und Multiranges.
2. **Kommt der Fehler zu oft?** Gibt es außer den bekannten Fällen einen gewöhnlichen Ablauf, der mit `ADJUST` abbricht, obwohl eine Anpassung möglich wäre?
3. **Hilft eine Wiederholung?** Gibt es einen Ablauf, der ohne gleichzeitige andere Änderungen jedes Mal mit diesem `40001` scheitert? Eine Anwendung würde ihn endlos wiederholen.
4. **Zwischen Berechnen und Anpassen** laufen jetzt `CHECK`, Policies und Berechnungen generierter Spalten. Was geschieht, wenn eine Funktion darin selbst in eine versionierte Tabelle schreibt und die Systemzeit weiterstellt? Stimmen danach `sys_start` und gespeicherte generierte Spalten, die davon abhängen?
5. **Die eigene ältere Version** kommt jetzt in die History. Stimmt ihr Inhalt, auch wenn dieselbe Transaktion sie mehrmals geändert hat, nach Savepoints mit Rollback und bei Spalten `WITHOUT SYSTEM VERSIONING`? Fehlt sie irgendwo, etwa beim Wechsel der Partition? Dort wird die Systemzeit weiterhin angepasst, wenn der Schlüssel in der anderen Partition eine spätere History hat.
6. **Vom Benutzer gesetzte Systemzeiten** und `SYSTEM VERSIONING SUSPEND`: Greift die Prüfung dort zu Recht nicht, und kommt kein falscher Fehler?
7. **Ohne `ADJUST` und ohne Versionierung:** Verhält sich `INSERT ... ON OVERLAP` genau wie in `ec80f53d`?
8. Beschreibt der geänderte Absatz zu `TIME CONFLICT ADJUST` in `doc/src/sgml/ddl.sgml` das richtig und verständlich?

**Belastungstest.** Es ist das Skript aus Runde 3, das in `GEMINI-RUNDE-3.md` steht:

```bash
awk '/^#!\/bin\/bash/{p=1} p&&/^```/{exit} p' GEMINI-RUNDE-3.md > befunde/runde-4/last.sh
PATH="$NEU/bin:$PATH" bash befunde/runde-4/last.sh 5565
grep -c "would start at system time" /tmp/review4-neu.log
```

Lücken, Überlappungen und Meldungen müssen überall 0 sein. Die letzte Zeile zählt, wie oft die neue Regel abgebrochen hat. Beim Entwickler waren das 16 von rund 8.000 Abbrüchen. Abbrüche mit 40001 und 40P01 sind normal.

Das Skript hat R3-1 nicht gefunden, weil keine seiner Tabellen einen gewöhnlichen `UNIQUE`-Schlüssel hat. Ergänze in einer Kopie eine Tabelle mit so einem Schlüssel und eine Suche nach doppelten Werten zur selben Systemzeit.

## Aufgabe 3: `DETACH PARTITION` (`16e19a83`)

1. Ist R3-3 behoben, auch bei `DETACH CONCURRENTLY`, mit Unterpartitionen und mit partitionierter History?
2. `SetHistoryReplicaIdentity()` in `tablecmds.c` liest mit `nowait` die Partitionen ohne Sperre. Kann die History dadurch `DEFAULT` bekommen, obwohl noch eine Partition `FULL` hat? Das wäre ein Fehler, der umgekehrte Fall nicht.

## So berichtest du

`befunde/runde-4/bericht.md` hat diesen Aufbau:

1. **Urteil** in einer Zeile: keine Befunde, Befunde ohne Datenverlust, oder Befunde mit Datenverlust oder Rechteproblem.
2. **Stand:** geprüfter Commit und ob du gebaut und getestet hast.
3. **R3-1 bis R3-6:** je eine Zeile mit `behoben`, `teilweise behoben` oder `nicht behoben`, dazu das Ergebnis auf beiden Ständen.
4. **Belastungstest:** die Ausgabe, auch die der ergänzten Kopie.
5. **Neue Befunde**, die schwersten zuerst, jeweils so:

```
### R4-<Nummer>: <ein Satz, was falsch ist>
- Schwere: kritisch | hoch | mittel | niedrig
- Herkunft: neu durch <Commit> | schon im Stand ec80f53d | unklar
- Stelle: <Datei:Zeile, Funktion>
- Nachweis: ausgeführt | nur gelesen
- Ablauf: <SQL, Skript oder Spec, alle Sitzungen, vollständig im Bericht>
- Erwartet: <Ergebnis nach den Regeln>
- Tatsächlich: <Ergebnis oder Fehlermeldung>
- Ursache: <warum der Code das tut>
- Sicherheit der Aussage: hoch | mittel | niedrig
```

6. **Antworten** auf jede Frage der Aufgaben 2 und 3, kurz.
7. **Nicht geprüft:** alles, was offen blieb.

| Schwere | Bedeutung |
| --- | --- |
| kritisch | stiller Datenverlust, falsche Ergebnisse ohne Fehler, umgangene Rechte |
| hoch | Absturz, Verklemmung, Dump oder Replikation bricht im normalen Gebrauch |
| mittel | unnötiger Fehler oder falsches Verhalten in seltenen Fällen |
| niedrig | falsche Meldung, Dokumentation weicht ab |

Die letzte Zeile lautet `Bericht abgeschlossen`. Schreibe Abläufe vollständig in den Bericht, denn nur diese eine Datei wird weitergegeben.
