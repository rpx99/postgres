# AGENTS.md – Native Bitemporalität für PostgreSQL 19

Du arbeitest im Quellcode von PostgreSQL, Zweig `REL_19_STABLE`.
Ziel ist die Patch-Serie aus `docs/bitemporal/SPEC.md`.

## Zuerst lesen

1. `docs/bitemporal/TASKS.md`: Arbeitspakete, Reihenfolge, Haltepunkte.
2. Aus `docs/bitemporal/SPEC.md` nur die Kapitel, die das Paket nennt.
3. `docs/bitemporal/STATUS.md`, falls vorhanden: Stand und Entscheidungen früherer Sitzungen.

Bei Widerspruch gilt: SPEC.md vor TASKS.md. Widerspricht der Quellcode der
Spezifikation, halte an und melde es. Passe die Spezifikation nie selbst an.

## Fakten, die leicht falsch angenommen werden

- `UPDATE/DELETE ... FOR PORTION OF` ist in PG 19 NICHT enthalten. Es wurde am
  15.09.2026 entfernt. Ältere Artikel und Beta-Dokumentation sind überholt.
- PG 19 hat `WITHOUT OVERLAPS` und `FOREIGN KEY (..., PERIOD ...)`, aber nur mit
  `NO ACTION`. Es gibt kein `PERIOD FOR`, keine Systemzeit, keine History.
- `SELECT ... FOR UPDATE` schützt nicht vor verlorenen Änderungen bei
  `FOR PORTION OF`. Die Reststücke hängen nicht an der alten Zeile.
- Der Commit-Zeitstempel ist keine exakte Sichtbarkeitsreihenfolge.

## Unverrückbare Regeln

1. Keine Änderung geht still verloren. Im Zweifel SQLSTATE `40001`.
2. MVCC, Snapshots, Heap-Seitenformat und Vacuum bleiben unverändert.
3. Abfragen und Änderungen auf nicht versionierten Tabellen behalten Plan und Verhalten.
4. History wird nur vom System geschrieben. Nutzer können sie lesen, löschen und
   auf `NULL` schwärzen, aber nie inhaltlich ändern.
5. `sys_start < sys_end` und `valid_from < valid_to` gelten in jeder Zeile.
6. Gültigkeitszeit darf in der Zukunft liegen, Systemzeit nie.
7. Perioden sind immer `[von, bis)`.
8. Standard bei Zeitkonflikten ist `ERROR`, nicht `ADJUST`.

## Arbeitsweise

- Ein Arbeitspaket je Sitzung und Branch (`bitemporal/p1a`, `bitemporal/p1b` ...).
- Zuerst die Tests aus der Spezifikation schreiben und fehlschlagen sehen, dann den Code.
- Kleine Commits, die jeweils bauen. Commit-Texte, Kommentare und Dokumentation auf Englisch.
- Bestehende Muster im PostgreSQL-Code übernehmen, keine neuen Abhängigkeiten.
- Änderst du Knotentypen oder Kataloge, prüfe Knotenfunktionen, `ruleutils.c`,
  `pg_dump`, Dokumentation und `catversion.h`.
- Bestehende erwartete Testausgaben nur ändern, wenn das Paket es ausdrücklich verlangt.
  Begründe jede solche Änderung.
- Nie einen Test abschwächen, überspringen oder löschen, damit er besteht.
- Pflege am Ende jeder Sitzung `docs/bitemporal/STATUS.md`: erledigt, offen,
  Annahmen, Abweichungen, Messwerte.

## Bauen und testen

```sh
./configure --enable-cassert --enable-debug --enable-tap-tests \
            --enable-injection-points --prefix="$PWD/inst" CFLAGS="-O0 -g3"
make -j"$(nproc)" world-bin

make check                                   # Regression
make -C src/test/isolation check             # Parallelität
make -C src/test/regress check-tests TESTS="without_overlaps"
make check-world -j8 >/dev/null              # vor jeder Abgabe
```

Temporale Schlüssel brauchen `btree_gist`. Tests, die es nutzen, gehören nach
`contrib/btree_gist` oder verwenden Range-Schlüssel wie `without_overlaps.sql`.

## Fertig heißt

- [ ] Alle Tests des Pakets bestehen, `make check-world` ist grün.
- [ ] Keine neuen Compiler-Warnungen, keine Grammatikkonflikte in `gram.y`.
- [ ] Parallele Fälle haben Isolationstests in beiden Reihenfolgen und unter
      `READ COMMITTED`, `REPEATABLE READ` und `SERIALIZABLE`.
- [ ] Dokumentation unter `doc/src/sgml` ist ergänzt.
- [ ] `STATUS.md` nennt jede Annahme und jede Abweichung.

## Anhalten und fragen

Halte an, beschreibe zwei Lösungswege mit Folgen und warte, wenn

- TASKS.md einen **HALT** nennt,
- ein neues reserviertes Schlüsselwort oder ein Grammatikkonflikt nötig scheint,
- sich das Verhalten bestehender SQL-Anweisungen ändern würde,
- eine Regel oben nicht einzuhalten ist,
- derselbe Test nach drei verschiedenen Ansätzen noch scheitert.

Behaupte nie, etwas sei geprüft, wenn der Lauf nicht stattgefunden hat.
Nenne in der Abgabe die ausgeführten Befehle und ihr Ergebnis.
