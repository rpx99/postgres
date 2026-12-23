# Arbeitspakete

Reihenfolge einhalten. **HALT** bedeutet: Ergebnis vorlegen und auf Freigabe warten.
Kapitelnamen verweisen auf `SPEC.md`. Dateinamen sind Hinweise und am Quellcode zu prüfen.

## P0 – Vorversuch (kein fertiger Code)

**Ziel:** Die Annahmen der Spezifikation am Quellcode von PG 19 prüfen.

- [ ] Grammatik-Versuch in einem Wegwerf-Branch: `FOR`-Klauseln hinter Tabellennamen,
      `UNTIL CHANGED`, `ON OVERLAP`, `OVERLAPPING PERIOD`, `WITHOUT GAPS`,
      `DELETE HISTORY`, `REDACT HISTORY`, `ERASE FROM`, `WITH SYSTEM VERSIONING (...)`.
      Kein Konflikt in `gram.y`, kein neues reserviertes Wort.
      Prüfen: `FOR UPDATE`, `FOR NO KEY UPDATE`, `FOR SHARE`, `FOR KEY SHARE`,
      `FOR READ ONLY`, `substring(x FROM 1 FOR key)`, `ON CONFLICT`, `WITH CHECK OPTION`.
- [ ] Freie Rechte-Bits in `parsenodes.h` / `acl.h` zählen (Spezifikation nimmt 15 von 32 an).
- [ ] Prüfen, ob `GENERATED ... STORED` als versteckte Range-Spalte in GiST, `WITHOUT OVERLAPS`
      und Fremdschlüsseln funktioniert.
- [ ] Bericht in `STATUS.md`: bestätigt, widerlegt, Vorschlag.

**HALT 0:** Bericht und Grammatikentscheidung freigeben lassen.

## P1a – `FOR PORTION OF` zurückholen

**Lesen:** DML-Verhalten, Lehren aus dem zurückgezogenen Patch.

- [ ] Ausgangspunkt ist der entfernte Code. Auf `REL_19_STABLE`:
      `git revert --no-commit a9d2f7282407a32280c72cd99e243d62033de57b`
      Der Commit heißt „Revert UPDATE/DELETE FOR PORTION OF“. Prüfe Titel und Inhalt vorher.
      Änderungen an den Release Notes verwerfen.
- [ ] Alle damals enthaltenen Regressions- und Isolationstests laufen wieder.

## P1b – Parallelität (wichtigstes Paket der Serie)

**Lesen:** DML-Verhalten → Konfliktregeln; Einpassen bei Überschneidungen → Schwierige Fälle.

- [ ] Zuerst Isolationstests: zwei Sitzungen, verschiedene und gleiche Portionen derselben
      Zeile, UPDATE/UPDATE, UPDATE/DELETE, DELETE/DELETE, jeweils Commit und Rollback der ersten.
- [ ] Regel: Wurde eine Zielzeile seit dem Snapshot des Statements von einer anderen
      Transaktion geändert oder gelöscht, folgt `40001`, auch unter `READ COMMITTED`.
      Betroffen ist vor allem der Weg über `TM_Updated` / `TM_Deleted` in `nodeModifyTable.c`.
- [ ] Rollt die erste Sitzung zurück, läuft die zweite normal weiter.
- [ ] Kein Fall meldet `UPDATE 0` oder `DELETE 0`, obwohl passende Zeilen existieren.

**HALT 1:** Isolationstests, Entwurf und Restlücken freigeben lassen.

## P1c – Bekannte Fehler

Ein Regressionstest je Fehler, dann beheben oder begründet ablehnen:

1. Klausel wird bei Views mit `DO INSTEAD`-Regel still ignoriert → Fehler
2. Parameter ohne Typ in `FROM $1 TO $2`
3. `EXPLAIN (GENERIC_PLAN)` scheitert
4. `EXPLAIN` wirft Laufzeitfehler bei `NULL`-Ziel
5. Interner Fehler bei Range-Opclass für konkrete Typen
6. Statement-Trigger für Reststücke feuern bei Vererbung auf der falschen Tabelle
7. `AFTER ROW`-Trigger feuern mitten im Statement
8. `BEFORE INSERT`-Trigger mit `NULL` verwirft Reststücke → Fehler
9. Grenzen werden mehrfach ausgewertet → einmal je Statement
10. `EXPLAIN` führt Nutzerfunktionen aus
11. `WITH CHECK OPTION` nennt die falsche Zeile
12. `NULL`-Grenzen werden als `NULL::unknown` ausgegeben
13. Nötige Rechte sind nicht dokumentiert
14. Irreführende Meldung bei doppelt benannter Range-Spalte in einer View

Quelle: http://www.mail-archive.com/pgsql-hackers@lists.postgresql.org/msg237842.html

Dazu die Kritik am Executor-Aufbau (Umschalten von `mtstate->operation`, Aufbau je Zeile
statt einmalig): http://www.mail-archive.com/pgsql-hackers@lists.postgresql.org/msg238549.html

## P1d – Einpassen

**Lesen:** Einpassen bei Überschneidungen (vollständig).

- [ ] `UNTIL CHANGED`
- [ ] `INSERT ... ON OVERLAP { ERROR | REPLACE | FILL }`
- [ ] Fehler `21000`, wenn bei `UPDATE ... FROM` mehrere Quellzeilen eine Zielzeile treffen
      oder Quellzeilen sich bei `REPLACE` gegenseitig überschneiden
- [ ] Alle 13 Lagen mit allen Befehlen; Sollwerte liefert `reference/model.sql`
- [ ] Zufallstest `fuzz()` auf die native Syntax umschreiben, danach mit mehreren Sitzungen.
      Prüfung dort: Endzustand entspricht einer seriellen Reihenfolge der erfolgreichen
      Transaktionen, keine Überlappung, keine verlorene Änderung.

**HALT 2**

## P2 – `PERIOD`

**Lesen:** Gesamtmodell; Eingriffe in den Core → Catalog, Perioden; Offene Enden und Kalender.

- [ ] `pg_period`, `PERIOD FOR`, `ADD/DROP PERIOD`, versteckte Range-Spalte, `INVISIBLE`
- [ ] Automatisch `NOT NULL` und Prüfung `von < bis`; Periodenname teilt den Namensraum der Spalten
- [ ] Vorhandene Range-Spalten funktionieren unverändert weiter
- [ ] `information_schema.periods`, `key_period_usage`; `pg_dump` für alles Neue

## P3 – Constraints

**Lesen:** Constraints (vollständig).

- [ ] `RESTRICT`, `CASCADE`, `SET NULL`, `SET DEFAULT` für temporale Fremdschlüssel
- [ ] Prüfung am Ende des Statements, zusätzlich `DEFERRABLE`
- [ ] `WITHOUT GAPS`
- [ ] Verschieben aller Nachbarzeilen in einem Statement gelingt

**HALT 3**

## P4a – Systemversionierung: Kern

**Lesen:** Eingriffe in den Core → Executor, „Welche Uhrzeit bekommt eine Transaktion?“;
Randfälle → Systemzeit und parallele Transaktionen.

- [ ] Kataloge, History-Tabelle, DDL, Kurzform
- [ ] Systemzeit beim ersten Schreiben, `pg_system_time()`, `pg_system_time_horizon()`
      einschließlich vorbereiteter Transaktionen
- [ ] History je Statement gesammelt schreiben; keine Zeile mit Dauer null
- [ ] `TIME CONFLICT ERROR | ADJUST`; Vergleich mit Elternzeilen bei Fremdschlüsseln
- [ ] Gleiche Mikrosekunde: fremde Transaktion ist Konflikt, eigene nicht
      (Subtransaktionen und Savepoints testen)
- [ ] Direkte Schreibzugriffe auf die History sind Fehler
- [ ] Nicht versionierte Tabellen: Laufzeit vorher und nachher messen

**HALT 4**

## P4b – Schemaänderungen und Aussetzen

**Lesen:** Schemaänderungen; History-Verwaltung → Versionierung aussetzen.

- [ ] Jede Zeile der Tabelle „Schemaänderungen“ als Test
- [ ] `WITHOUT SYSTEM VERSIONING` je Spalte
- [ ] `SUSPEND` / `RESUME`, `pg_versioning_gap`, Warnung bei `AS OF`

## P5 – Zeitreisen

**Lesen:** Abfragen und Zeitreisen (vollständig); Planner.

- [ ] `FOR SYSTEM_TIME` in allen Formen, danach `FOR valid_time`, danach
      `FOR PORTION OF` in `SELECT` (filtert und kürzt)
- [ ] Views, vorbereitete Anweisungen, Plan-Cache, Session-Zeitreise
- [ ] Vergleich jedes alten Standes mit einer unabhängigen Kopie, wie in `fuzz()`

**HALT 5**

## P6 – Rechte und Löschen

**Lesen:** History-Verwaltung und DSGVO; Privilegien (beide vollständig).

- [ ] Drei Rechte; `GRANT ALL` enthält sie nicht; Eigentümer hat sie nicht automatisch
- [ ] `DELETE HISTORY` mit `WHERE`, `USING`, `BEFORE`, `REASON`, `RETURNING`
- [ ] `REDACT HISTORY` nur auf `NULL`; Schlüssel- und Zeitspalten verboten
- [ ] `ERASE`; keine neue History-Zeile
- [ ] `pg_history_erasure`, `pg_history_complete()`; keine Bedingungswerte in Katalog oder Log
- [ ] Reihenfolge `UPDATE`, dann `REDACT HISTORY` in einer Transaktion entfernt den Namen überall
- [ ] Row Level Security auf alten Versionen, `CREATE POLICY ... FOR HISTORY`
- [ ] Negativtests: Jede Aktion der Rechte-Tabelle scheitert ohne das nötige Recht

**HALT 6:** zusätzlich Sicherheitsprüfung durch eine Person.

## P7 – Dump, Upgrade, Replikation

**Lesen:** Replikation, Backup und Upgrade.

- [ ] `pg_dump` / `pg_restore` mit identischen `AS OF`-Ergebnissen; `--no-history`
- [ ] `pg_upgrade`; `OVERRIDING SYSTEM VALUE`; `pg_check_versioning()`
- [ ] Logische Replikation von Haupt- und History-Tabelle samt Löschungen; `publish_history`

**HALT 7:** P4 bis P7 gehören in dieselbe Version. Vorher nicht produktiv einsetzen.

## P8 – Temporale Joins und Aggregation

**Lesen:** Temporale Joins und Auswertungen; Fallstricke aus der Fachliteratur.

- [ ] Nur Umschreibung in normales SQL, kein eigener Executor-Knoten
- [ ] Inner, Left, Right, Full, Semi, Anti
- [ ] `GROUP BY ... PERIOD`; ohne weitere Gruppierung auch Abschnitte mit `count = 0`
- [ ] Tagesvergleich mit Zufallsdaten für jede Form

## P9 – Fristen und Partitionen

**Lesen:** History-Verwaltung → Aufbewahrung; Performance → Partitionen anlegen.

- [ ] `HISTORY RETENTION MINIMUM/MAXIMUM`, `ALIGN YEAR`
- [ ] `PARTITION BY SYSTEM_TIME` mit Hintergrundprozess und Default-Partition
- [ ] Ausfall des Prozesses verhindert kein Schreiben
- [ ] `pg_stat_history`

**HALT 8:** Gesamtabnahme.

---

# Prompts zum Kopieren

**Start**

> Lies AGENTS.md und docs/bitemporal/TASKS.md. Bearbeite nur Paket P0. Schreibe den
> Bericht nach docs/bitemporal/STATUS.md und halte dann an.

**Weiter**

> Lies AGENTS.md, docs/bitemporal/STATUS.md und das Paket <PAKET> in
> docs/bitemporal/TASKS.md samt den dort genannten Kapiteln in SPEC.md. Nenne mir zuerst
> die Testfälle, die du schreiben wirst. Schreibe dann die Tests, danach den Code.
> Halte am nächsten HALT an.

**Prüfung in einer frischen Sitzung**

> Du hast diesen Code nicht geschrieben. Suche im Branch <BRANCH> nach Fehlern gegenüber
> docs/bitemporal/SPEC.md. Schwerpunkte: verlorene Änderungen bei parallelen Sitzungen,
> falsche AS-OF-Ergebnisse, umgangene Rechte, Trigger, Vererbung, Partitionen, EXPLAIN,
> vorbereitete Anweisungen. Belege jeden Fund mit einem Test, der fehlschlägt. Behebe nichts.
