# Status

## P0 – Vorversuch, abgeschlossen am 23.12.2026, wartet auf HALT 0

**Ergebnis:** Die Serie ist grammatisch machbar: 0 Konflikte, kein neues reserviertes
Wort. Dafür muss die Syntax an fünf Stellen präzisiert werden. Die versteckte
Range-Spalte trägt, bricht aber an vier Stellen mit Aussagen der Spezifikation.
Es wurde kein fertiger Code geschrieben und `SPEC.md` nicht verändert.

### Abweichung: Basis ist `master` (20devel), nicht `REL_19_STABLE`

`rpx99/postgres` enthält nur `master`. Alle Ergebnisse gelten für `230af82`.

- `a9d2f728…` (aus TASKS.md) gibt es dort nicht. Das Gegenstück ist `a4b26b8f`,
  „Revert UPDATE/DELETE FOR PORTION OF“, 15.09.2026. Es macht 23 Commits rückgängig.
- Die Grammatik weicht von PG 19 ab, mindestens durch den Operator `IMPLIES`
  (`a06f5636`). Der Versuch ist auf `REL_19_STABLE` zu wiederholen.
- `git revert --no-commit a4b26b8f` auf `master` ergibt Konflikte in 6 Dateien:
  `create_view.sgml`, `rewriteHandler.c`, `ruleutils.c`, `catversion.h`,
  `updatable_views.sql` und `.out`. Auf `REL_19_STABLE` nicht getestet.

### 1. Grammatik

Je Klausel gemessen mit `bison`, Shift/Reduce-Konflikte. Reduce/Reduce gab es nie.

| Klausel | Wie in SPEC.md | Konfliktfrei mit |
| --- | --- | --- |
| `SELECT … FOR SYSTEM_TIME / valid_time / PORTION OF` | 50 | Token `FOR_LA`, Vorrang für `TO`, Alias ohne `AS` nur als Nicht-Schlüsselwort |
| `UPDATE/DELETE … FOR PORTION OF`, `UNTIL CHANGED` | 4 | Vorrang für `TO`, wie im entfernten Code |
| `INSERT … ON OVERLAP` | 0 | – |
| `JOIN … OVERLAPPING PERIOD` | 0 | – |
| `GROUP BY … PERIOD x` | 4 | `x` beginnt mit einem Nicht-Schlüsselwort (`valid_time`, `c.valid_time`) |
| `PERIOD FOR`, `WITHOUT GAPS`, `ROW START/END`, `INVISIBLE` | 0 | `DROP PERIOD` braucht `opt_column` in der Regel |
| `WITH SYSTEM VERSIONING (…)`, auch ohne Klammern | 0 | – |
| `ALTER TABLE … ADD SYSTEM VERSIONING` | 1 | Vorrangregel, siehe Entscheidung B |
| `DELETE HISTORY`, `ERASE` … `REASON` | 17 bis 20 | `REASON` nach `USING` nur zusammen mit `WHERE` |
| `GRANT …`, `CREATE POLICY … FOR HISTORY`, Trigger | 0 | – |
| Prädikate `CONTAINS`, `EQUALS`, `PRECEDES` … (nicht in P0 verlangt) | 0 | eigene Vorrangstufe; nur Konflikte gezählt, nicht gebaut |
| **Alles zusammen** | – | **0** |

Neu sind 21 Schlüsselwörter, alle nicht reserviert und ohne `AS` als Spaltenalias
nutzbar. `SYSTEM_TIME` muss kein Schlüsselwort sein, der Name genügt.

**`FOR_LA` betrifft mehr Stellen, als SPEC.md nennt.** Neben `substring` und den
Sperrklauseln auch: `overlay`, `CREATE POLICY … FOR UPDATE`, `REVOKE GRANT OPTION FOR
UPDATE`, `REVOKE … OPTION FOR`, `USER MAPPING FOR key`, `TRANSFORM FOR`,
`MAPPING FOR`, `SELECT t.for key` und in ecpg `DECLARE … CURSOR FOR`.

Folgen für Anwender:

- `FROM t FOR SYSTEM_TIME AS OF x history` ist ein Fehler, `AS history` geht.
- Eine Periode namens `key`, `no`, `read`, `share` oder `update` braucht Anführungszeichen.
- `FROM interval '1' year TO d` braucht Klammern, wie schon im entfernten Code.

Tests des Versuchs: `syntax-check.sql` 94 von 96 wie erwartet. Die zwei Abweichungen
sind der eben genannte `interval`-Fall und `TABLESAMPLE` hinter einer Zeitklausel. Das
zweite habe ich nicht eingebaut; SPEC.md regelt die Reihenfolge nicht.

### 2. Rechte-Bits: bestätigt

15 von 32 belegt, 17 frei. `h`, `H` und `v` sind frei. Zu beachten:

- `ACL_ALL_RIGHTS_RELATION` ist zugleich `GRANT ALL`, Eigentümer-Standard und Prüfung
  auf gültige Rechte. Die drei neuen Rechte brauchen eine zweite Maske.
- `REVOKE ALL` nutzt dieselbe Maske und entzöge die neuen Rechte nicht. SPEC.md schweigt.

### 3. Versteckte Range-Spalte (`GENERATED … STORED`)

Bestätigt: `NOT NULL`, `PRIMARY KEY`/`UNIQUE … WITHOUT OVERLAPS`, `EXCLUDE`, GiST-Index,
`FOREIGN KEY … PERIOD` mit mehreren Elternzeilen, `date` und `timestamptz`, Größe 14 und
22 Byte. Virtuelle Spalten lassen sich nicht indizieren.

| Befund | Widerspricht | Vorschlag |
| --- | --- | --- |
| Fremdschlüssel auf einen `DEFERRABLE`-Schlüssel ist verboten (`55000`) | Constraints → Prüfzeitpunkt | Prüfung am Statement-Ende neu bauen, ohne den Schlüssel als `DEFERRABLE` zu markieren |
| `ALTER COLUMN valid_from TYPE` ist verboten (`0A000`) | Schemaänderungen → `ALTER COLUMN TYPE` | Range-Spalte im selben Befehl neu ableiten |
| `UPDATE`/`DELETE` scheitern in einer Publikation (`42P10`), weil der Schlüssel eine nicht veröffentlichte generierte Spalte enthält | Replikation | Periodenspalten immer veröffentlichen oder Grenzspalten als Identität |
| `ON UPDATE CASCADE`, `SET NULL` sind bei generierten Spalten verboten (`42601`) | Constraints → Aktionen | Aktion auf `valid_from`/`valid_to` anwenden |

Weitere Folgen: Der entfernte Code verbot `FOR PORTION OF` auf generierten Spalten
(`e994f956`), er muss für `PERIOD` also auf die Grenzspalten wirken. `BEFORE`-Trigger
sehen die Spalte als `NULL`. Vertauschte Grenzen melden `22000` statt der `CHECK`-Verletzung.

### 4. Weitere Beobachtungen

- **Parallelität:** Die Isolationstests und die Dokumentation des entfernten Codes
  beschreiben den Verlust unter `READ COMMITTED` selbst. Nicht erneut nachgestellt.
- **P1c:** Die Punkte 2, 3, 4 und 10 (Parameter ohne Typ, `EXPLAIN`) sind im entfernten
  Code laut Commit-Text schon behoben (`438f0272`, `140fdfcd`), 12 zumindest für Regeln.
  Der Rest ist offen oder ungeprüft. Die verlinkte Fehlerliste habe ich nicht gelesen.
- **P8:** TASKS.md verlangt Semi- und Anti-Joins, SPEC.md definiert dafür keine Syntax.

### Entscheidungen für HALT 0

**A. Basis.** (1) `REL_19_STABLE` in den Fork holen und dort arbeiten, *empfohlen*, weil
es der Vorgabe entspricht. (2) Auf `master` bleiben: 6 Konflikte in P1a, dafür der
Entwicklungszweig, bei dem man auch einreichen würde.

**B. `ALTER TABLE t ADD system versioning`** ist heute gültiges SQL: Spalte `system` vom
Typ `versioning`. (1) Vorrangregel, *empfohlen*: Nur diese Form ändert ihre Bedeutung,
`ADD COLUMN system versioning` bleibt. (2) Token `SYSTEM_LA`: trifft zusätzlich
`CREATE TABLE t(system versioning)` und `SELECT system versioning`.

**C. Syntaxregeln** aus Abschnitt 1 übernehmen: Alias, `GROUP BY PERIOD`, `REASON`.

**D. Vier Vorschläge** aus Abschnitt 3 in SPEC.md aufnehmen.

### Ausgeführte Prüfungen

Alle auf dem Stand des Grammatik-Versuchs, mit `--enable-cassert`, `-O1`, ohne Compiler-Warnungen.

| Lauf | Ergebnis |
| --- | --- |
| `make -C src/test/regress check` | 243 von 243 |
| `make -C src/test/isolation check` | 144 von 144 |
| `make -C src/interfaces/ecpg check` | 66 von 66 |
| `make -C src/pl/plpgsql check` | 13 von 13 |
| `contrib/btree_gist`, `contrib/pg_stat_statements` (vor der letzten Platzhalter-Änderung) | bestanden |
| `reference/joins.sql`, `reference/model.sql` auf unverändertem 20devel | wie erwartet |

Nicht gelaufen: `make check-world`.

### Dateien

- `p0/grammar-spike.patch`: Wegwerf-Versuch auf `230af82`. Er erkennt nur Syntax und
  verwirft die Klauseln. Nicht als Vorlage übernehmen.
- `p0/syntax-check.sql`, `p0/generated-range.sql`: die Prüfskripte.
