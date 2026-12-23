# Paket „Bitemporal für PostgreSQL 19“

| Datei | Zweck |
| --- | --- |
| `AGENTS.md` | Arbeitsregeln, gehört ins Wurzelverzeichnis des PostgreSQL-Quellcodes |
| `docs/bitemporal/SPEC.md` | Spezifikation |
| `docs/bitemporal/TASKS.md` | Arbeitspakete, Haltepunkte und fertige Prompts |
| `docs/bitemporal/reference/model.sql` | Referenzmodell für Überschneidungen, mit Zufallstest |
| `docs/bitemporal/reference/joins.sql` | Referenzabfragen für temporale Joins |
| `docs/bitemporal/reference/*.expected.txt` | Ergebnis beider Skripte auf PostgreSQL 16 |

## Einrichten

1. PostgreSQL-Quellcode klonen und `REL_19_STABLE` auschecken.
2. Inhalt dieses Pakets ins Wurzelverzeichnis kopieren.
   Gibt es dort schon eine `AGENTS.md`, beide Dateien zusammenführen.
3. Codex im Wurzelverzeichnis starten und den Prompt „Start“ aus `TASKS.md` senden.

Das Referenzmodell ist ein Trigger-Prototyp. Es dient als Vergleich für Tests,
nicht als Vorlage für den Core und nicht für den produktiven Einsatz.
