# Native Bitemporalität für PostgreSQL 19 – Spezifikation

Stand: 23.12.2026

PostgreSQL 19 hat temporale Schlüssel und Fremdschlüssel, aber keine Systemzeit, keine `PERIOD`-Definition und kein `FOR PORTION OF`. Diese Spezifikation ergänzt das als Patch-Serie auf Basis von PG 19.

PG 19 ist seit dem 19. November 2026 fertig ([Ankündigung](https://postgresql.org/about/news/postgresql-19-released-3449)). Neue Funktionen kommen nicht mehr in fertige Versionen. Die Serie lässt sich also als eigener Build auf PG 19 betreiben oder für eine spätere Hauptversion einreichen.

## Kernentscheidungen

1. **Getrennte History-Tabelle.** Aktuelle Zeilen bleiben in der Haupttabelle, alte Versionen wandern in eine zweite Tabelle. Normale Abfragen lesen nur die Haupttabelle.
2. **MVCC bleibt unverändert.** Systemzeit ist eine gespeicherte Spalte, keine neue Sichtbarkeitsregel.
3. **Periode und Versionierung sind zwei Dinge.** Ihre Vermischung war ein Hauptvorwurf gegen den Versionierungs-Patch von 2019–2021 ([Vik Fearing](https://www.postgresql.org/message-id/d56b4e27-deab-62ac-1d5f-7710b3afefd4%40postgresfriends.org)).
4. **Kein stiller Datenverlust.** Zeitliche Konflikte zwischen Transaktionen enden mit SQLSTATE `40001`. Die Anwendung wiederholt die Transaktion.
5. **History ist nicht fälschbar.** Sie lässt sich lesen, löschen und schwärzen, aber nie inhaltlich ändern.
6. **Gültigkeitszeit darf in der Zukunft liegen, Systemzeit nie.**

### Abweichungen vom Auftrag

| Im Auftrag | In dieser Spezifikation | Grund |
| --- | --- | --- |
| `FOR PORTION OF` ist in PG 19 vorhanden | Teil dieser Serie, mit neuer Konfliktregel | Am 15.09.2026 aus PG 19 und dem Entwicklungszweig entfernt ([Commit-Mail](http://www.mail-archive.com/pgsql-committers@lists.postgresql.org/msg49053.html)) |
| `SELECT ... FOR PORTION OF valid_time` | `FOR valid_time AS OF / FROM / BETWEEN` filtert, `FOR PORTION OF` filtert und schneidet zu | Beides wird gebraucht, bedeutet aber Verschiedenes |
| `WITH SYSTEM VERSIONING AND APPLICATION TIME` | Entfällt | `PERIOD FOR valid_time` sagt es bereits; eine zweite Angabe könnte widersprechen |
| `SUSPEND` ohne weitere Regel | Hinterlässt eine protokollierte Lücke | Sonst behauptet die History falsche Werte |
| Löschen als einziges DSGVO-Mittel | Zusätzlich `ERASE` und `REDACT HISTORY` | Aufbewahrungspflichten verbieten oft das Löschen ganzer Zeilen |
| Nicht genannt | Temporale Joins, Aggregation, Session-Zeitreise, einpassender INSERT, Randfälle | Ohne sie fehlt die Auswertung |

## Ausgangslage

### Was PostgreSQL 19 kann

| Funktion | Stand in PG 19 |
| --- | --- |
| `PRIMARY KEY` / `UNIQUE (…, valid_at WITHOUT OVERLAPS)` | Vorhanden, über GiST; braucht `btree_gist` |
| `FOREIGN KEY (…, PERIOD valid_at)` | Vorhanden, nur `NO ACTION` |
| `range_minus_multi()`, `multirange_minus_multi()` | Vorhanden |
| `PERIOD FOR name (von, bis)` | Fehlt; die Zeitspalte muss ein Range- oder Multirange-Typ sein |
| `UPDATE` / `DELETE FOR PORTION OF` | Fehlt, im September entfernt |
| `CASCADE`, `SET NULL`, `SET DEFAULT`, `RESTRICT` bei temporalen Fremdschlüsseln | Fehlt |
| Systemzeit, `FOR SYSTEM_TIME`, History | Fehlt; die Dokumentation verweist auf Trigger und Erweiterungen |

Quellen: [Temporale Tabellen in PG 19](https://www.postgresql.org/docs/19/ddl-temporal-tables.html), [Release Notes](https://www.postgresql.org/docs/19/release-19.html).

### Warum `FOR PORTION OF` entfernt wurde

Unter `READ COMMITTED` ging bei zwei parallelen Änderungen derselben Zeile die zweite still verloren. Die Datenbank meldete `UPDATE 0`, aber keinen Fehler ([Zusammenfassung](https://tapoueh.org/blog/2026/09/getting-ready-for-postgresql-19/)). Auch der dokumentierte Ausweg `SELECT … FOR UPDATE` hilft nicht sicher: Die neu eingefügten Restzeilen hängen nicht an der alten Zeile ([Review von Andres Freund](http://www.mail-archive.com/pgsql-hackers@lists.postgresql.org/msg238549.html)). Der Fehler ließ sich für diese Spezifikation mit zwei Sitzungen nachstellen.

### Was andere Datenbanken können

Nur Teradata hat einen eigenen temporalen Join. MySQL hat keine temporalen Tabellen. „–“ heißt: in den gelesenen Quellen nicht belegt.

| System | Gültigkeitszeit | Systemzeit | Zeitreise | Temporaler Fremdschlüssel | Temporaler Join | History löschen |
| --- | --- | --- | --- | --- | --- | --- |
| [IBM Db2](https://www.ibm.com/docs/en/SSEPEK_12.0.0/admin/src/tpc/db2z_temporaltables.html) | Ja, `BUSINESS_TIME` | Ja, eigene History-Tabelle | `AS OF`, auch [für die Session](https://www.ibm.com/docs/en/SSEPEK_13.0.0/sqlref/src/tpc/db2z_currenttemporalsystemtime.html) | [Ab Db2 12 für z/OS](https://www.ibm.com/support/knowledgecenter/SSEPEK_12.0.0/wnew/src/tpc/db2z_12_temporalri.html); unter Linux [Syntaxfehler](https://www.postgresql.org/message-id/CA+renyUts-ksRKL3V+9kTnRCAJdb8Xc3T1L+yCVscNZQKT4Yvw@mail.gmail.com) | – | [`DELETE` oder Partition abhängen](https://www.ibm.com/docs/en/SSEPGG_10.1.0/com.ibm.db2.luw.admin.dbobj.doc/doc/c0058816.html) |
| [MariaDB](https://mariadb.com/kb/en/system-versioned-tables/) | [Ja, mit `FOR PORTION OF`](https://mariadb.com/docs/server/reference/sql-structure/temporal-tables/application-time-periods) | Ja, in derselben Tabelle | `AS OF`, `BETWEEN`, `FROM … TO`, `ALL` | – | – | `DELETE HISTORY` mit eigenem Recht |
| [SQL Server](https://learn.microsoft.com/en-us/sql/relational-databases/tables/temporal-table-considerations-and-limitations) | – | Ja, eigene History-Tabelle | [`AS OF`, auch durch Views](https://learn.microsoft.com/en-us/sql/relational-databases/tables/querying-data-in-a-system-versioned-temporal-table) | – | – | Direkt nicht erlaubt, solange Versionierung läuft |
| [Oracle](https://docs.oracle.com/en/database/oracle/oracle-database/18/vldbg/control-validity-visibility-data.html) | Ja, Temporal Validity | Ja, [Flashback Time Travel](https://docs.oracle.com/en-us/iaas/autonomous-database-serverless/doc/flashback-time-travel-autonomous.html) | Je Abfrage und je Session | – | – | Aufbewahrungsdauer und Purge |
| [SAP HANA](https://blogs.sap.com/2019/04/11/whats-new-in-hana-2.0-sps04-sql/) | Ja, mit `FOR PORTION OF` | Ja, eigene History-Tabelle | `AS OF`, `FROM … TO` | – | – | – |
| [Teradata](https://docs.teradata.com/r/3DafgTXkYQcuFo1UwxUtiQ/hqI44nCqK55GjajjmV6Zbg) | Ja, `VALIDTIME` | Ja, `TRANSACTIONTIME` | `AS OF` in beiden Dimensionen | Ja | Ja, `SEQUENCED VALIDTIME` | Nur mit [`NONTEMPORAL`](https://docs.teradata.com/r/Enterprise_IntelliFlex_VMware/Temporal-Table-Support/Examples/Modifying-Temporal-Tables/Example-Current-or-Sequenced-Delete-from-a-Bitemporal-Table) |
| [XTDB](https://docs.xtdb.com/about/time-in-xtdb.html) | Ja, jede Tabelle | Ja, jede Tabelle | `AS OF` in beiden Dimensionen | – | – | [`ERASE`](https://docs.xtdb.com/reference/main/sql/txs.html) über beide Zeiten |
| MySQL | Nein | Nein, [Wunsch offen](https://bugs.mysql.com/bug.php?id=120432) | – | – | – | – |

### Was übernommen wird

- **Db2:** getrennte History-Tabelle, Session-Zeitreise und eine wählbare Regel bei Zeitkonflikten
- **MariaDB:** `DELETE HISTORY` mit eigenem Recht, Kurzform und Partitionierung nach Systemzeit
- **SQL Server:** Zeitreise durch Views und `CONTAINED IN`
- **Teradata:** temporaler Join als eigene Operation
- **XTDB:** `ERASE` für die vollständige Löschung
- **Erweiterung [`periods`](https://github.com/xocolatl/periods):** Spalten, die keine Version auslösen

Die Erweiterungen `periods`, `temporal_tables` und `pg_bitemporal` bleiben Umwege über Trigger und Funktionen. Erweiterungen können die SQL-Grammatik nicht ändern.

## Gesamtmodell

Eine bitemporale Tabelle beantwortet zwei Fragen getrennt: Wann gilt etwas, und seit wann wissen wir es?

*Diagram: Normale Abfragen lesen nur die Haupttabelle (Gesamtmodell · 2 Tabellen, 4 Zugriffswege)*

SELECT ohne Zeitklausel · liest nur heutiges Wissen\
INSERT, UPDATE, DELETE · schreibt die Haupttabelle\
SELECT … FOR SYSTEM\_TIME · liest beide Tabellen\
DELETE HISTORY, REDACT HISTORY · trifft nur alte Versionen\
Haupttabelle · heutiger Wissensstand · enthält auch geplante, künftige Zeilen · sys\_end ist immer infinity · Schlüssel und Constraints gelten hier\
alte Version bei Änderung\
History-Tabelle · frühere Wissensstände · nur das System schreibt hinein · eigene Rechte zum Lesen und Löschen · optional nach Systemzeit partitioniert

Die Haupttabelle hält den heutigen Wissensstand. Jede Änderung verschiebt die abgelöste Fassung in die History.

|  | Gültigkeitszeit (`valid_time`) | Systemzeit (`SYSTEM_TIME`) |
| --- | --- | --- |
| Bedeutung | Wann der Sachverhalt gilt | Wann die Datenbank ihn kannte |
| Wer setzt sie | Anwendung | Datenbank |
| Zukunft erlaubt | Ja | Nein |
| Nachträglich änderbar | Ja | Nein |
| Typ | `date` oder `timestamptz` | `timestamptz` |
| Offenes Ende | `'infinity'` | `'infinity'` |

Beide Perioden schließen den Beginn ein und das Ende aus: `[von, bis)`.

### Unveränderliche Regeln

1. Je Schlüssel gibt es zu jedem Punkt beider Zeiten höchstens eine Zeile.
2. Alle Zeilen einer Transaktion tragen dieselbe Systemzeit, außer bei `ADJUST`.
3. In jeder Zeile gilt `sys_start < sys_end` und `valid_from < valid_to`.
4. Eine alte Version ändert nie ihren Inhalt. Erlaubt sind nur Löschen und Schwärzen.
5. Eine Tabelle ohne Zeitklausel verhält sich in Abfragen wie eine gewöhnliche Tabelle.

## Syntax

Eckige Klammern sind optional. „Standard“ und „Erweiterung“ stehen jeweils im Kommentar.

### Tabelle anlegen

```sql
CREATE TABLE contracts (
    id           bigint NOT NULL,
    customer_id  bigint NOT NULL,
    rate         numeric(12,2),
    note         text WITHOUT SYSTEM VERSIONING,         -- Erweiterung (MariaDB)

    valid_from   date,
    valid_to     date,
    PERIOD FOR valid_time (valid_from, valid_to),        -- Standard

    sys_start    timestamptz GENERATED ALWAYS AS ROW START [INVISIBLE],
    sys_end      timestamptz GENERATED ALWAYS AS ROW END   [INVISIBLE],
    PERIOD FOR SYSTEM_TIME (sys_start, sys_end),         -- Standard

    PRIMARY KEY (id, valid_time WITHOUT OVERLAPS),       -- Standard
    FOREIGN KEY (customer_id, PERIOD valid_time)         -- Standard
        REFERENCES customers (id, PERIOD valid_time)
        [ON DELETE | ON UPDATE NO ACTION | RESTRICT | CASCADE | SET NULL | SET DEFAULT]
)
WITH SYSTEM VERSIONING (                                 -- Standard, Optionen: Erweiterung
    HISTORY TABLE hist_contracts,
    HISTORY TABLESPACE archiv,
    HISTORY PARTITION BY SYSTEM_TIME INTERVAL '1 year',
    HISTORY RETENTION MINIMUM '8 years' ALIGN YEAR MAXIMUM '10 years',
    TIME CONFLICT { ERROR | ADJUST }
);

-- Kurzform: unsichtbare Systemspalten sys_start und sys_end, History contracts_history
CREATE TABLE contracts (...) WITH SYSTEM VERSIONING;

-- Eine vorhandene Range-Spalte gilt weiter direkt als Periode (wie in PG 18/19)
PRIMARY KEY (id, valid_at WITHOUT OVERLAPS)
```

`HISTORY TABLE …` und `PARTITION BY SYSTEM_TIME …` ohne Klammern werden ebenfalls angenommen, wie im Auftrag geschrieben.

### Tabelle ändern

```sql
ALTER TABLE t ADD PERIOD FOR valid_time (valid_from, valid_to);
ALTER TABLE t DROP PERIOD FOR valid_time;
ALTER TABLE t ADD SYSTEM VERSIONING [( … )];             -- legt fehlende Systemspalten an
ALTER TABLE t ADD SYSTEM VERSIONING (HISTORY TABLE alt_hist);   -- vorhandene History übernehmen
ALTER TABLE t DROP SYSTEM VERSIONING [KEEP HISTORY | DROP HISTORY];
ALTER TABLE t SET SYSTEM VERSIONING SUSPEND;
ALTER TABLE t SET SYSTEM VERSIONING RESUME;
ALTER TABLE t DROP COLUMN c [KEEP HISTORY | DROP HISTORY];
ALTER TABLE t ALTER COLUMN sys_start SET { VISIBLE | INVISIBLE };
```

### Daten ändern

```sql
UPDATE t FOR PORTION OF valid_time FROM a TO b SET … WHERE …;      -- Standard
DELETE FROM t FOR PORTION OF valid_time FROM a TO b WHERE …;       -- Standard

-- Erweiterung: nur bis zur nächsten bereits geplanten Änderung
UPDATE t FOR PORTION OF valid_time FROM a UNTIL CHANGED SET … WHERE …;

-- Erweiterung: Verhalten bei belegtem Zeitraum
INSERT INTO t … ON OVERLAP { ERROR | REPLACE | FILL };

-- Übernahme alter Bestände, nur mit dem Recht SYSTEM VERSIONING
INSERT INTO t (…, sys_start, sys_end) OVERRIDING SYSTEM VALUE VALUES (…);
```

### Daten abfragen

```sql
SELECT … FROM t
    [FOR SYSTEM_TIME AS OF ts                            -- Standard
                   | FROM ts1 TO ts2                     -- Standard
                   | BETWEEN [SYMMETRIC] ts1 AND ts2     -- Standard
                   | CONTAINED IN (ts1, ts2)             -- Erweiterung (SQL Server)
                   | ALL]                                -- Erweiterung (MariaDB, SQL Server)
    [FOR valid_time AS OF d | FROM d1 TO d2 | BETWEEN d1 AND d2]   -- Erweiterung (ähnlich Db2)
    [FOR PORTION OF valid_time FROM d1 TO d2]            -- Erweiterung: filtert und schneidet zu
    [AS] alias;

SET default_system_time = '2026-02-01 00:00 Europe/Berlin';  -- Session-Zeitreise
SET default_valid_time  = '2027-01-01';
```

### History verwalten

```sql
DELETE HISTORY FROM t [FOR SYSTEM_TIME BEFORE ts] [WHERE …] [REASON '…'] [RETURNING …];
DELETE HISTORY FROM t BEFORE SYSTEM_TIME ts;             -- MariaDB-Schreibweise
REDACT HISTORY t (spalte [, …]) WHERE …;                 -- setzt Werte auf NULL
ERASE FROM t WHERE …;                                    -- aktuelle Zeilen und History zugleich
```

## DML-Verhalten

Jede Änderung legt die alte Fassung ab und schreibt die neue. `FOR PORTION OF` teilt die Zeile zusätzlich an den Grenzen der Portion.

*Chart: Korrektur, Änderung und Storno ergeben fünf Fassungen (Ein Vertrag in beiden Zeiten · Werte aus dem Prototyp)*

| Wert | Gültigkeitszeit | Systemzeit | Tabelle |
| --- | --- | --- | --- |
| 100 | [2026-01-01, 2027-01-01) | [2026-01-10, 2026-05-01) | History |
| 110 | [2027-01-01, infinity) | [2026-01-10, 2026-03-01) | History |
| 115 | [2027-01-01, infinity) | [2026-03-01, 2026-06-01) | History |
| 100 | [2026-01-01, 2026-07-01) | [2026-05-01, infinity) | Haupttabelle |
| 105 | [2026-07-01, 2027-01-01) | [2026-05-01, infinity) | Haupttabelle |

So entstand das Bild:

1. **10.01.:** Anlage mit 100 für 2026 und bereits geplanten 110 ab 2027.
2. **01.03.:** Korrektur der Planung von 110 auf 115, vor ihrem Beginn.
3. **01.05.:** Änderung auf 105 ab Juli mit `UNTIL CHANGED`. Die Planung für 2027 bleibt stehen.
4. **01.06.:** Storno der Planung für 2027.

### Regeln je Operation

| Operation | Haupttabelle | History |
| --- | --- | --- |
| `INSERT` | Neue Zeile mit aktueller Systemzeit | – |
| `UPDATE` | Zeile geändert, `sys_start` neu; ganzer Gültigkeitszeitraum betroffen | Alte Zeile, `sys_end` = Systemzeit |
| `UPDATE … FOR PORTION OF` | Geänderter Teil plus bis zu zwei Reststücke, alle mit neuem `sys_start` | Alte Zeile einmal |
| `DELETE` | Zeile entfernt | Alte Zeile |
| `DELETE … FOR PORTION OF` | Nur Reststücke bleiben | Alte Zeile einmal |
| `MERGE`, `COPY FROM`, `ON CONFLICT` | Wie die jeweilige Einzeloperation | Wie die Einzeloperation |
| Kaskade eines Fremdschlüssels | Wie `UPDATE` oder `DELETE` | Wie dort |

Bei Multirange-Spalten entsteht höchstens ein Reststück mit mehreren Bereichen.

### Korrektur oder fachliche Änderung

Beides ist derselbe Befehl. Der Unterschied liegt nur in der Portion:

| Absicht | Befehl | Wirkung |
| --- | --- | --- |
| Ab Juli gilt ein neuer Wert | `FOR PORTION OF valid_time FROM '2026-07-01' UNTIL CHANGED` | Vergangenheit bleibt, Zukunft ändert sich |
| Der Februar war falsch | `FOR PORTION OF valid_time FROM '2026-02-01' TO '2026-03-01'` | Nur der Februar wird berichtigt |
| Der ganze Satz war falsch | `UPDATE` ohne Portion | Gesamter Zeitraum berichtigt |

Die Systemzeit hält in allen Fällen fest, was vorher geglaubt wurde. Ein eigener Befehl `CORRECT` wäre überflüssig.

### Konfliktregeln

1. **`FOR PORTION OF`:** Wurde eine Zielzeile seit Beginn des Statements von einer anderen Transaktion geändert oder gelöscht, endet das Statement mit `40001`. Das gilt auch unter `READ COMMITTED`.
2. **Systemzeit:** Trägt eine Zeile bereits eine Systemzeit, die gleich oder später ist als die eigene, und stammt sie nicht aus der eigenen Transaktion, folgt ebenfalls `40001`.
3. **`TIME CONFLICT ADJUST`:** Statt des Fehlers bekommt die neue Zeile die vorhandene Systemzeit plus eine Mikrosekunde, dazu eine Warnung. Db2 bietet dieselbe Wahl mit [`systime_period_adj`](https://www.ibm.com/docs/en/SSHRBY/com.ibm.db2.luw.admin.config.doc/doc/r0058934.html).

Ein eigenes Sperren des Schlüssels vor dem Statement vermeidet den Fehler. Im Test mit `pg_advisory_xact_lock` gingen beide Änderungen durch.

### Weitere Festlegungen

- Periodenspalten dürfen bei `FOR PORTION OF` nicht in `SET` stehen.
- Systemspalten sind nie direkt setzbar, außer mit `OVERRIDING SYSTEM VALUE`.
- `RETURNING` liefert die geänderten Zeilen, nicht die Reststücke.
- Die gemeldete Zeilenzahl zählt getroffene Zeilen, nicht die Reststücke.
- `WHERE CURRENT OF` und `FOR PORTION OF` schließen sich aus.

## Einpassen bei Überschneidungen

Jede Änderung wirkt nur innerhalb ihrer Portion. Alles außerhalb behält Wert und Zeitraum, egal wie viele Zeilen sich wie überschneiden.

*Chart: Eine Portion trifft eine Zeile in 13 möglichen Lagen (Lagen von Zeile und Portion · Ergebnis bei UPDATE und DELETE)*

Angrenzende Zeilen (Lage 2 und 12) sind nicht betroffen, weil das Ende eines Zeitraums nicht mehr dazugehört.

### Ein `INSERT`, der sich einpasst (Erweiterung)

Im Standard scheitert ein `INSERT` an jeder Überschneidung. Die Anwendung muss dann selbst zerschneiden, und genau dort entstehen Fehler. Deshalb gibt es drei Regeln zur Wahl:

```sql
INSERT INTO contracts (id, rate, valid_from, valid_to)
VALUES (1, 9, '2026-05-05', '2026-05-18')
ON OVERLAP { ERROR | REPLACE | FILL };
```

- **`ERROR`** (Standard): Fehler `23P01`, sobald ein Tag schon belegt ist.
- **`REPLACE`**: Der neue Satz gewinnt. Vorhandene Zeilen werden zurückgeschnitten, geteilt oder entfernt.
- **`FILL`**: Der Bestand gewinnt. Der neue Satz füllt nur die freien Lücken, notfalls in mehreren Zeilen.

| Lage der vorhandenen Zeile | `UPDATE` | `DELETE` | `REPLACE` | `FILL` |
| --- | --- | --- | --- | --- |
| Davor, danach, angrenzend (1, 2, 12, 13) | Nichts | Nichts | Neuer Satz daneben | Neuer Satz daneben |
| Ragt vorn heraus (3, 4) | Hinterer Teil geändert | Vorderer Teil bleibt | Vorderer Teil bleibt, dann neuer Satz | Alte Zeile bleibt, Rest dahinter gefüllt |
| Ragt hinten heraus (6, 11) | Vorderer Teil geändert | Hinterer Teil bleibt | Neuer Satz, dann hinterer Teil | Rest davor gefüllt, alte Zeile bleibt |
| Umschließt (5) | Mitte geändert, 3 Zeilen | Loch in der Mitte, 2 Zeilen | Neuer Satz in der Mitte, 3 Zeilen | Nichts eingefügt |
| Innen oder gleich (7 bis 10) | Ganze Zeile geändert | Zeile weg | Neuer Satz ersetzt alles | Lücken davor und danach gefüllt |

### Mehrere Zeilen und eine Lücke

Bestand im Mai: Wert 1 vom 2. bis 8., Wert 2 vom 8. bis 12., Lücke, Wert 3 vom 15. bis 25. Die Portion reicht vom 5. bis 18., der neue Wert ist 9.

| Befehl | Ergebnis (Wert: von–bis) |
| --- | --- |
| `UPDATE … FOR PORTION OF` | 1: 2–5, 9: 5–8, 9: 8–12, 9: 15–18, 3: 18–25 |
| `DELETE … FOR PORTION OF` | 1: 2–5, 3: 18–25 |
| `INSERT … ON OVERLAP REPLACE` | 1: 2–5, 9: 5–18, 3: 18–25 |
| `INSERT … ON OVERLAP FILL` | 1: 2–8, 2: 8–12, 9: 12–15, 3: 15–25 |

Der wichtigste Unterschied: `UPDATE` lässt die Lücke offen, `REPLACE` schließt sie.

### Schwierige Fälle

| Fall | Festgelegtes Verhalten | Beleg |
| --- | --- | --- |
| Alle Nachbarn um einen Tag verschieben | Prüfung am Ende des Statements. Bei sofortiger Prüfung je Zeile scheitert es, obwohl das Ergebnis gültig ist. | Beides getestet |
| Grenze zwischen zwei Nachbarn verschieben | `FOR PORTION OF` mit dem Wert des Nachbarn. Es entsteht eine zusätzliche Zeile mit gleichem Wert. | Festlegung |
| `SET rate = rate * 1.1` über mehrere Zeilen | Jede Zeile rechnet mit ihrem eigenen Wert. Reststücke behalten den alten. | Festlegung |
| `WHERE` trifft nur einen Teil der Zeilen in der Portion | Nur diese ändern sich, die anderen bleiben unberührt | Festlegung |
| Zwei überlappende Portionen in einer Transaktion | Die spätere gewinnt im gemeinsamen Teil. In der History steht nur der Stand vor der Transaktion. | Getestet |
| Schlüssel wird so geändert, dass Zeiträume kollidieren | Fehler `23P01`, kein automatisches Einpassen | Getestet |
| `INSERT … SELECT` mit `REPLACE`, Quellzeilen überschneiden sich gegenseitig | Fehler `21000`, weil die Reihenfolge nicht festliegt | Festlegung |
| Zwei Sitzungen fügen überlappend ein | Die zweite wartet. Danach `23P01` bei `ERROR`, sonst `40001`. | Festlegung |
| Storno einer Änderung in der Mitte | `DELETE` hinterlässt eine Lücke. Soll der Vorgänger weitergelten, ist ein `UPDATE` mit dessen Wert richtig. | Festlegung |
| Tabelle hat zusätzlich eine eindeutige Zeilen-ID | Db2 vergibt für Reststücke neue Identity-Werte. Hier werden alle Spalten kopiert, damit der Schlüssel stabil bleibt; eine reine Zeilen-ID verletzt dann `UNIQUE`. Die ID muss mit `valid_time` kombiniert werden. | Festlegung |
| Berechnete Spalten hängen an `valid_from` | Werden für jedes Teilstück neu berechnet | Festlegung |
| Elternzeile wird geteilt, Kinder hängen daran | Prüfung am Ende des Statements über alle Teilstücke zusammen | Festlegung |
| Alte Versionen | Werden nie zerschnitten. Einpassen betrifft nur aktuelle Zeilen. | Getestet |

### Wie das geprüft wurde

Alle 13 Lagen liefen mit allen Befehlen. Dazu kamen fünf Zufallsläufe mit zusammen 2.000 Änderungen aus acht Arten, jede verglichen mit einem Modell, das jeden Tag einzeln speichert. Über 276.183 Tageswerte gab es keine Abweichung, weder im aktuellen Stand noch in den alten Ständen. Kein Zeitpunkt war doppelt belegt.

Der Test lief mit einer Sitzung im Prototyp auf PostgreSQL 16. Für den Core gehört derselbe Zufallstest mit mehreren Sitzungen zur Abnahme.

## Fallstricke aus der Fachliteratur

Die Fachbücher beschreiben Fehler, die in SQL leicht passieren und lange unbemerkt bleiben. Jeder davon hat hier eine feste Regel.

### Drei Arten von Anweisungen

Snodgrass unterscheidet, wie eine Anweisung mit der Zeit umgeht ([Kapitel 6, 7 und 10](https://www2.cs.arizona.edu/~rts/tdbbook.pdf)). Viele Fehler entstehen, weil eine Art gemeint und eine andere geschrieben ist.

| Art | Frage | In dieser Spezifikation |
| --- | --- | --- |
| Current | Was gilt jetzt? | `FOR valid_time AS OF CURRENT_DATE`; Änderung ab heute mit `FROM CURRENT_DATE TO 'infinity'` |
| Sequenced | Was galt zu jedem Zeitpunkt? | `FOR PORTION OF`, `OVERLAPPING PERIOD`, `GROUP BY … PERIOD` |
| Nonsequenced | Zeit ist nur eine normale Spalte | Gewöhnliches SQL auf `valid_from` und `valid_to` |

In der Systemzeit sind Änderungen immer „current“. Dadurch bleiben von 27 denkbaren Änderungsarten einer bitemporalen Tabelle neun übrig: `INSERT`, `UPDATE` und `DELETE` in je drei Arten der Gültigkeitszeit.

### Falsche Ergebnisse, die plausibel aussehen

Die Beispiele wurden auf PostgreSQL 16 nachgestellt.

| Fehler | Beispiel | Regel |
| --- | --- | --- |
| `UPDATE … FROM` mit einer zweiten temporalen Tabelle | Der Zins ändert sich im Jahr dreimal. Einfaches `UPDATE` schreibt für das ganze Jahr nur den ersten Wert. | Trifft mehr als eine Quellzeile zu, folgt Fehler `21000`. Richtig ist ein temporaler Join mit `INSERT … ON OVERLAP REPLACE`. |
| Zählung überspringt leere Zeiträume | Dienstplan: Wo niemand eingeteilt ist, fehlt die Zeile, statt 0 zu zeigen. | Ohne weitere Gruppierung liefert `GROUP BY PERIOD` auch Abschnitte mit 0 |
| `NOT EXISTS` statt `EXCEPT ALL` | Drei gleiche Zeilen minus eine: richtig sind 2, `NOT EXISTS` ergibt 0 | Temporales `EXCEPT ALL` zählt je Zeitpunkt |
| Erst zusammenfassen, dann summieren | Zwei Verträge mit je 100 überlappen. Nach dem Coalescing ist die Summe 100 statt 200. | Coalescing nur als letzter Schritt |
| Jahresbetrag wird geteilt | 1.200 je Jahr in zwei Halbjahren ergibt 2.400 | Nur Werte speichern, die zu jedem Zeitpunkt gelten, etwa einen Monatssatz |
| `BETWEEN valid_from AND valid_to` | Am Wechseltag treffen zwei Zeilen | `FOR valid_time AS OF` verwenden |
| Duplikat entsteht ohne Schreibvorgang | Zwei Zeilen werden erst durch Zeitablauf gleichzeitig gültig | `WITHOUT OVERLAPS` prüft den ganzen Zeitraum, nicht nur heute |

Die Fehler bei der Zählung und bei EXCEPT ALL sind in der Forschung als „aggregation gap bug“ und „bag difference bug“ bekannt. Betroffen sind mehrere frühere Ansätze, bei der Aggregation auch Teradata ([Dignös, Glavic u. a.](https://arxiv.org/pdf/1902.04938)).

### Prüfregel für temporale Abfragen

Eine sequenced Abfrage ist genau dann richtig, wenn sie an jedem Zeitpunkt dasselbe liefert wie die normale Abfrage auf dem Schnappschuss dieses Zeitpunkts. Die Literatur nennt das „snapshot reducibility“. Der Tagesvergleich in dieser Spezifikation prüft genau diese Eigenschaft und gehört in die Regressionstests.

### Regeln für die Modellierung

1. **Raten statt Summen.** Werte müssen eine Teilung überstehen. Muss ein Betrag anteilig umgerechnet werden, geschieht das in der Abfrage.
2. **Fachliche Daten getrennt halten.** Vertragsbeginn und -ende sind eigene Spalten. Eine Teilung von `valid_time` verdeckt sonst die echte Laufzeit ([Db2-Leitfaden](https://public.dhe.ibm.com/ps/products/db2/info/devWorks_pdfs/Best_practices/DB2BP_Temporal_Data_Management_1012.pdf)).
3. **Spalten nach Änderungsrhythmus trennen.** Wer Name, Adresse und Tarif in einer Tabelle hält, bekommt bei jeder Änderung eine neue Fassung aller drei. Date, Darwen und Lorentzos zerlegen deshalb bis zur sechsten Normalform. Für die Praxis genügt es, häufig wechselnde Spalten auszulagern.
4. **Rückwirkende Korrekturen nur mit Systemzeit.** Eine Tabelle, die nur Gültigkeitszeit hat, überschreibt den alten Wert spurlos. Johnston sieht darin [einen Fehler des Standards](https://www.sciencedirect.com/book/monograph/9780124080676/bitemporal-data). `ADD PERIOD` ohne Versionierung gibt daher einen Hinweis aus.
5. **Schlüssel stabil halten.** Der fachliche Schlüssel bleibt bei Teilungen gleich.

### Lücken und Episoden

Johnston und Weis nennen eine Folge lückenlos anschließender Zeilen eine Episode. Sie, nicht die einzelne Zeile, ist der Elternteil eines temporalen Fremdschlüssels. Das entspricht der Regel im Kapitel „Constraints“, nach der mehrere Elternzeilen zusammen zählen.

- Ein `DELETE` in der Mitte teilt eine Episode in zwei.
- Ein `INSERT` in die Lücke verbindet zwei Episoden wieder.
- Ob Lücken erlaubt sind, ist eine fachliche Regel. Dafür gibt es `WITHOUT GAPS`, siehe „Constraints“.

## Abfragen und Zeitreisen

Ohne Zeitangabe liefert eine Abfrage den heutigen Wissensstand, aber alle Gültigkeitszeiträume. Zukünftige Zeilen sind also enthalten.

| Klausel | Trifft eine Zeile, wenn |
| --- | --- |
| keine | sie in der Haupttabelle steht |
| `FOR SYSTEM_TIME AS OF t` | `sys_start <= t AND sys_end > t` |
| `FOR SYSTEM_TIME FROM a TO b` | `sys_start < b AND sys_end > a`, nur wenn `a < b` |
| `FOR SYSTEM_TIME BETWEEN a AND b` | `sys_start <= b AND sys_end > a`, nur wenn `a <= b` |
| `FOR SYSTEM_TIME CONTAINED IN (a, b)` | `sys_start >= a AND sys_end <= b` |
| `FOR SYSTEM_TIME ALL` | immer |
| `FOR valid_time …` | dieselben Regeln auf `valid_from` und `valid_to` |
| `FOR PORTION OF valid_time FROM a TO b` | wie `FROM a TO b`; `valid_from` und `valid_to` werden auf das Fenster gekürzt |

### Beide Dimensionen zusammen

Die Klauseln wirken unabhängig voneinander, die Reihenfolge ist egal.

| Frage | Abfrage |
| --- | --- |
| Was gilt heute? | `FOR valid_time AS OF CURRENT_DATE` |
| Was gilt nach heutiger Planung am 1.6.2027? | `FOR valid_time AS OF '2027-06-01'` |
| Was galt am 1.3. nach heutigem Wissen? | `FOR valid_time AS OF '2026-03-01'` |
| Was dachten wir am 1.2. über den 1.6.2027? | `FOR SYSTEM_TIME AS OF '2026-02-01' FOR valid_time AS OF '2027-06-01'` |
| Welche Fassungen gab es je? | `FOR SYSTEM_TIME ALL` |

### Regeln

- **Wiederholbarkeit:** `AS OF t` ist erst stabil, wenn keine ältere schreibende Transaktion mehr läuft. Im Test lieferte dieselbe Abfrage erst 0, dann 1 Zeile. `pg_system_time_horizon()` gibt den letzten stabilen Zeitpunkt zurück. Revisionssichere Berichte nutzen einen Wert bis zu diesem Horizont.
- **Zukunft:** `FOR SYSTEM_TIME AS OF` mit einem Zeitpunkt nach `now()` ist ein Fehler. Künftiges Wissen gibt es nicht.
- **Views:** Die Klausel an einer View gilt für alle versionierten Tabellen darin. Enthält die View keine, ist das ein Fehler.
- **Session-Zeitreise:** `default_system_time` wirkt auf alle versionierten Tabellen ohne eigene Klausel. Solange der Wert gesetzt ist, sind Änderungen an diesen Tabellen gesperrt, wie in [Db2](https://www.ibm.com/support/knowledgecenter/en/SSEPEK_12.0.0/admin/src/tpc/db2z_alteringtemporaltables.html). `CURRENT_DATE` bleibt unverändert.
- **Sperren:** `FOR UPDATE` zusammen mit einer Systemzeit-Klausel ist ein Fehler.
- **Schema:** Alte Versionen erscheinen im heutigen Tabellenschema.
- **Prädikate:** Für `PERIOD` gelten `CONTAINS`, `OVERLAPS`, `EQUALS`, `PRECEDES`, `SUCCEEDS`, `IMMEDIATELY PRECEDES` und `IMMEDIATELY SUCCEEDS`. Sie werden auf die Range-Operatoren `@>`, `&&`, `=`, `<<`, `>>` und `-|-` abgebildet.

### Unterschied zwischen zwei Wissensständen

```sql
SELECT * FROM contracts FOR SYSTEM_TIME AS OF :neu
EXCEPT
SELECT * FROM contracts FOR SYSTEM_TIME AS OF :alt;
```

Bei unsichtbaren Systemspalten zeigt das neue und fachlich geänderte Zeilen. Auch Reststücke geteilter Zeilen erscheinen, weil ihr Zeitraum neu ist.

## Temporale Joins und Auswertungen

Ein temporaler Join verknüpft Zeilen nur für die Zeit, in der beide gelten. Den inneren Join kann man in SQL:2011 mit \`OVERLAPS\` selbst schreiben. Für Outer, Semi und Anti-Joins, Aggregate und Mengenoperationen bietet der Standard nichts ([Jungwirth](https://illuminatedcomputing.com/posts/2024/07/temporal-ops/)).

### Syntax (Erweiterung)

```sql
-- Join: Ergebnis trägt den gemeinsamen Zeitraum vt
SELECT c.id, r.rating, vt
FROM contracts c
LEFT JOIN ratings r ON r.customer_id = c.customer_id
     OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt;

-- Aggregation: ein Ergebnis je Zeitabschnitt, in dem sich nichts ändert
SELECT customer_id, vt, sum(rate)
FROM contracts
GROUP BY customer_id, PERIOD valid_time AS vt;
```

| Operation | Ergebnis |
| --- | --- |
| `INNER` | Schnittmenge der beiden Zeiträume |
| `LEFT`, `RIGHT` | Schnittmenge, plus nicht abgedeckte Reststücke mit `NULL` |
| `FULL` | Schnittmenge, plus Reststücke beider Seiten |
| Semi-Join | Nur die abgedeckten Stücke der linken Zeile |
| Anti-Join | Nur die nicht abgedeckten Stücke |
| `GROUP BY … PERIOD` | Neue Gruppe an jeder Grenze eines Zeitraums. Ohne weitere Gruppierung auch Abschnitte ohne Zeilen, mit count = 0. |

### Zusammenspiel mit der Systemzeit

Im Normalfall legt `FOR SYSTEM_TIME AS OF` zuerst den Wissensstand fest. Danach läuft der Join über die Gültigkeitszeit. Ein Join über `PERIOD SYSTEM_TIME` ist ebenso erlaubt und zeigt, welche Fassungen gleichzeitig bekannt waren.

Ein Join über beide Dimensionen auf einmal ist in Version 1 ausgeschlossen. Die Reststücke wären Rechteckflächen, und deren Zerlegung ist nicht eindeutig.

### Gleichwertige Abfragen in PG 19

Diese Abfragen legen die Bedeutung fest. Geprüft wurden sie mit Zufallsdaten gegen eine Auswertung Tag für Tag: 0 Abweichungen bei 130 bis 4.505 Tageswerten je Abfrage. `vt` ist hier eine `daterange`-Spalte.

```sql
-- Inner Join
SELECT a.k, a.v, b.v, a.vt * b.vt AS vt
FROM a JOIN b ON a.k = b.k AND a.vt && b.vt;

-- Anti-Join; Left Join = Inner Join UNION ALL Anti-Join
SELECT a.k, a.v, g AS vt
FROM a
CROSS JOIN LATERAL (SELECT range_agg(b.vt) AS m
                    FROM b WHERE b.k = a.k AND b.vt && a.vt) x
CROSS JOIN LATERAL unnest(datemultirange(a.vt) - coalesce(x.m, '{}')) g;

-- Aggregation je konstantem Abschnitt
WITH p AS (SELECT lower(vt) AS d FROM a UNION SELECT upper(vt) FROM a),
     i AS (SELECT daterange(d, lead(d) OVER (ORDER BY d)) AS vt FROM p)
SELECT i.vt, count(*), sum(a.v)
FROM i JOIN a ON a.vt && i.vt
WHERE upper(i.vt) IS NOT NULL
GROUP BY i.vt;

-- Angrenzende gleiche Zeiträume zusammenfassen (Coalescing)
SELECT k, v, unnest(range_agg(vt)) AS vt FROM a GROUP BY k, v;

-- Lücken in einem Fenster finden
SELECT k, unnest(datemultirange(daterange('2026-01-01','2026-05-01')) - range_agg(vt)) AS vt
FROM a GROUP BY k;
```

Die Aggregation oben setzt begrenzte Zeiträume voraus. Bei offenem Ende liefert `upper()` `NULL`; die native Umsetzung behandelt das als letzten Abschnitt.

Sie lässt außerdem leere Abschnitte weg. Soll eine Zählung dort 0 zeigen, braucht sie ein Fenster und einen `LEFT JOIN`. Diese Fassung stimmte im Test an allen 120 Tagen:

```sql
WITH w AS (SELECT daterange('2026-01-01','2026-05-01') AS f),
     p AS (SELECT lower(f) AS d FROM w UNION SELECT upper(f) FROM w
           UNION SELECT lower(vt) FROM a, w WHERE f @> lower(vt)
           UNION SELECT upper(vt) FROM a, w WHERE f @> upper(vt)),
     i AS (SELECT daterange(d, lead(d) OVER (ORDER BY d)) AS vt FROM p)
SELECT i.vt, count(a.vt)
FROM i LEFT JOIN a ON a.vt && i.vt
WHERE NOT upper_inf(i.vt)
GROUP BY i.vt;
```

### Umsetzung

1. **Stufe 1:** Der Rewriter erzeugt die Abfragen oben. Der Planner nutzt vorhandene Joins und GiST-Indizes.
2. **Stufe 2:** Ein eigener Executor-Knoten sortiert beide Seiten nach Schlüssel und Beginn und verarbeitet sie in einem Durchlauf. Er berechnet Schnittmengen und Reststücke zusammen.

Ein älterer Vorschlag mit den Operatoren `ALIGN` und `NORMALIZE` deckte dieselben Fälle ab ([pgsql-hackers](https://www.postgresql.org/message-id/CALNdv1h7TUP24Nro53KecvWB2kwA67p%2BPByDuP6_1GeESTFgSA%40mail.gmail.com)). Er überließ die Zerlegung aber dem Anwender; hier bleibt sie intern.

**Nicht gemeint** ist ein `ASOF JOIN`, der den zeitlich nächsten Messwert sucht. Dafür genügt `LATERAL … ORDER BY … LIMIT 1`.

## Randfälle

Die mit „getestet“ markierten Fälle liefen in einem Trigger-Prototyp auf PostgreSQL 16. Die anderen sind Festlegungen ohne Test.

### Zukünftige Anlagen

| Fall | Festgelegtes Verhalten | Beleg |
| --- | --- | --- |
| Vertrag wird heute für 2027 angelegt | Erlaubt. `sys_start` ist heute, `valid_from` liegt in der Zukunft. | Getestet |
| Abfrage ohne Filter auf `valid_time` | Liefert heutige und geplante Zeile. Summen zählen sonst doppelt. Daher `FOR valid_time AS OF` oder `default_valid_time` nutzen. | Getestet |
| Geplanter Satz wird vor Beginn korrigiert (110 → 115) | Neue Fassung ersetzt die alte. `AS OF` vor der Korrektur zeigt weiter 110. | Getestet |
| Änderung ab 1.7. mit offenem Ende, 2027 ist schon geplant | `TO 'infinity'` überschreibt auch die Planung für 2027. `UNTIL CHANGED` lässt sie stehen. | Getestet |
| Storno vor Beginn | `DELETE`. Die Zeile bleibt als „geplant, nie wirksam“ in der History. Erkennbar an `sys_end` vor `valid_from`. | Getestet |
| Geplante Zeile wird wirksam | Es passiert kein Schreibvorgang: kein Trigger, keine Replikation, keine neue Version. Folgejobs müssen nach Datum suchen. | Festlegung |
| Materialisierte Sicht mit „heute gültig“ | Veraltet um Mitternacht ohne Änderung. Sie muss täglich erneuert werden. | Festlegung |
| Kunde endet, bevor der geplante Vertrag endet | Temporaler Fremdschlüssel lehnt ab. Mehrere anschließende Elternzeilen zählen zusammen. | Logik getestet |
| Kunde wird später gekürzt, geplante Verträge hängen daran | Fehler bei `NO ACTION`. Bei `CASCADE` endet auch der Vertrag. | Festlegung |
| Zwei Planvarianten für denselben Zeitraum | Nicht möglich, `WITHOUT OVERLAPS` verbietet es. Varianten brauchen ein eigenes Schlüsselfeld. | Festlegung |
| Löschanfrage bei geplanten Zeilen | `DELETE HISTORY` trifft sie nicht, denn sie sind aktuell. `ERASE` trifft beides. | Festlegung |

Die Wahl zwischen „überschreiben“ und „stehen lassen“ ist in Personalsystemen bekannt. Oracle HCM nennt sie [Replace und Retain](https://docs.oracle.com/en/cloud/saas/human-resources/23d/fahdl/options-for-updating-date-effective-objects-with-future-dated.html).

### Rückwirkende Änderungen

| Fall | Festgelegtes Verhalten | Beleg |
| --- | --- | --- |
| Februar war 90 statt 100, bekannt seit Juni | Zeile wird in drei Teile geteilt. Alle drei bekommen das neue `sys_start`. | Getestet |
| Portion trifft keine Zeile oder ist leer | 0 Zeilen, kein Fehler | Getestet |
| Portion ragt über das Vertragsende hinaus | Nur der vorhandene Teil ändert sich. Lücken werden nie gefüllt. | Festlegung |
| `FROM` ≥ `TO` oder `NULL` als Grenze | Fehler. Offene Enden schreibt man als `'infinity'` oder `'-infinity'`. | Festlegung |
| Geteilte Zeilen haben wieder gleiche Werte | Kein automatisches Zusammenfassen. Coalescing erfolgt in der Abfrage. | Festlegung |
| Bereits gemeldeter Stichtag ändert sich | Bericht mit `FOR SYSTEM_TIME AS OF` bleibt gleich | Getestet |

### Offene Enden und Kalender

| Fall | Festgelegtes Verhalten | Beleg |
| --- | --- | --- |
| `NULL` und `'infinity'` als Ende | Für Ranges verschieden: Die Differenz ergibt den Rest `[infinity,)`. `PERIOD` erzwingt daher `NOT NULL` und `'infinity'`. | Getestet |
| `9999-12-31` aus Altsystemen | Ist nicht „offen“ und hinterlässt den Rest `[9999-12-31,)`. Beim Import in `'infinity'` umwandeln. | Getestet |
| Endedatum ist inklusiv gemeint | Perioden enden exklusiv. 31.12.2026 wird zu 1.1.2027. | Getestet |
| Zeitumstellung bei `timestamptz` | Der 29.3.2026 dauert in Berlin 23 Stunden. Für Tagesgenauigkeit `date` verwenden. | Getestet |
| Doppelte Stunde am 25.10.2026 | 02:30 Uhr ist mehrdeutig. Ohne Offset wählt PostgreSQL die Winterzeit. | Getestet |
| Verschiedene Zeitzonen je Session | `CURRENT_DATE` hängt von `TimeZone` ab. Stichtage explizit übergeben. | Festlegung |

### Systemzeit und parallele Transaktionen

| Fall | Festgelegtes Verhalten | Beleg |
| --- | --- | --- |
| Zwei Änderungen derselben Zeile in einer Transaktion | Eine History-Zeile, keine Zeile mit Dauer null | Getestet |
| Anlegen und Löschen in einer Transaktion | Keine Spur in der History | Getestet |
| Zeile stammt von einer Transaktion mit späterer Systemzeit | `40001`, oder Anpassung bei `ADJUST` | Getestet |
| Uhr springt zurück | Wie oben | Getestet |
| Zwei Sitzungen ändern verschiedene Portionen derselben Zeile | `40001` unter jeder Isolationsstufe | Verlust unter `READ COMMITTED` nachgestellt |
| Vertrag hat ältere Systemzeit als sein Kunde | Fremdschlüsselprüfung vergleicht auch `sys_start` und meldet `40001`. Sonst zeigt `AS OF` einen Vertrag ohne Kunden. | Anomalie nachgestellt |
| Rollback und Savepoints | History ist normaler Tabelleninhalt und wird mit zurückgerollt | Festlegung |
| `sys_start` gleich bis auf die Mikrosekunde | Der Core vergleicht die Transaktionsnummer. Fremde gleiche Zeit gilt als Konflikt. | Festlegung |

### Rechte und Mandanten

| Fall | Festgelegtes Verhalten | Beleg |
| --- | --- | --- |
| Kunde wechselt von Mandant A zu B | Row Level Security prüft jede Version mit ihren eigenen Werten. A sieht also weiter die alte Version. | Getestet |
| A soll nichts mehr sehen | Eigene Policy `FOR HISTORY` anlegen, die den aktuellen Mandanten prüft | Festlegung |

## Constraints

Constraints gelten nur für aktuelle Zeilen. Alte Versionen erfüllten sie zu ihrer Zeit; die History-Tabelle prüft nichts nach.

| Constraint | Verhalten | Änderung gegenüber PG 19 |
| --- | --- | --- |
| `PRIMARY KEY (id, valid_time WITHOUT OVERLAPS)` | Je `id` keine überlappenden Zeiträume | Perioden als Name erlaubt |
| `UNIQUE (…, valid_time WITHOUT OVERLAPS)` | Wie oben, `NULL` in den Schlüsselspalten erlaubt | Perioden als Name erlaubt |
| `FOREIGN KEY (…, PERIOD valid_time)` | Elternzeilen decken zusammen den ganzen Zeitraum des Kindes ab | Aktionen ergänzt, Vergleich von `sys_start` |
| `EXCLUDE USING gist (…)` | Unverändert, Perioden als Ausdruck nutzbar | Perioden als Name erlaubt |
| `CHECK` | `valid_from < valid_to` entsteht automatisch mit `PERIOD` | Neu |

### Aktionen bei temporalen Fremdschlüsseln

- **`CASCADE`:** löscht oder ändert beim Kind nur den Teil, der bei den Eltern wegfällt. Intern ist das ein `FOR PORTION OF`.
- **`SET NULL`, `SET DEFAULT`:** wirken ebenfalls nur auf diesen Teil. Das Kind wird dafür geteilt.
- **`RESTRICT`:** schlägt nur fehl, wenn ein tatsächlich verwendeter Zeitpunkt wegfällt. So verhält sich auch [Db2 für z/OS](https://www.postgresql.org/message-id/CA+renyUts-ksRKL3V+9kTnRCAJdb8Xc3T1L+yCVscNZQKT4Yvw@mail.gmail.com).

Für die ersten drei Aktionen gab es bereits einen Patch in der Serie zu [Application Time](https://www.postgresql.org/message-id/CA+renyX-eV+2hFUaZg3BSREqLE7dh+LoWm7ZqhFAiGsirjjtRQ@mail.gmail.com).

### Integrität über beide Zeiten

Ein Fremdschlüssel gilt in der Systemzeit automatisch, wenn alle Zeilen einer Transaktion dieselbe Systemzeit tragen und kein Kind älter ist als seine Eltern. Die zweite Bedingung prüft der Core zusätzlich, siehe „Randfälle“.

`DELETE HISTORY` kann diese Integrität in der Vergangenheit aufheben. Ein `AS OF` kann dann Verträge ohne Kunden zeigen. Das ist gewollt und wird in der Dokumentation genannt.

### Temporale und normale Tabellen gemischt

- Kind temporal, Eltern normal: ein gewöhnlicher Fremdschlüssel ohne `PERIOD`.
- Kind normal, Eltern temporal: in Version 1 nicht erlaubt. Es fehlt eine eindeutige Regel, zu welchem Zeitpunkt die Elternzeile gelten muss.

### Lückenlose Zeiträume erzwingen (Erweiterung)

Für manche Daten ist eine Lücke ein Fehler, etwa bei einem Rating oder einer Steuerklasse. Der Standard kennt dafür nichts. Snodgrass schreibt es als Assertion, Celko als [Fremdschlüssel auf die Vorgängerzeile](https://www.red-gate.com/simple-talk/databases/sql-server/t-sql-programming-sql-server/contiguous-time-periods/).

```sql
PRIMARY KEY (id, valid_time WITHOUT OVERLAPS WITHOUT GAPS)
```

- Je `id` bilden alle Zeilen zusammen einen einzigen durchgehenden Zeitraum.
- Geprüft wird am Ende der Transaktion. So darf ein `DELETE` eine Lücke öffnen, die ein `INSERT` danach schließt.
- Anfang und Ende bleiben frei wählbar.

### Prüfzeitpunkt

Temporale Constraints prüfen am Ende des Statements und sind zusätzlich `DEFERRABLE`. Snodgrass empfiehlt sogar `INITIALLY DEFERRED`, weil fachlich eine Änderung oft mehrere Statements braucht. Mit `FOR PORTION OF` und `ON OVERLAP` genügt meist eines, deshalb bleibt die Prüfung je Statement der Standard.

## History-Verwaltung und DSGVO

`DELETE HISTORY` allein erfüllt keine Löschpflicht. Personenbezogene Daten stehen auch in der aktuellen Zeile, in Statistiken, im WAL und in Backups. Dieses Kapitel ersetzt keine Rechtsberatung.

### Drei Befehle für drei Fälle

| Befehl | Wirkung | Typischer Anlass |
| --- | --- | --- |
| `DELETE HISTORY` | Entfernt alte Versionen, aktuelle Zeile bleibt | Aufbewahrungsfrist abgelaufen |
| `REDACT HISTORY` | Setzt Spalten in alten Versionen auf `NULL`, Zeile bleibt | Name muss weg, Buchung muss bleiben |
| `ERASE` | Entfernt aktuelle Zeile und alle Versionen, ohne neue History-Zeile | Vollständige Löschung |

`REDACT` kann nur auf `NULL` setzen, nie auf einen anderen Wert. So bleibt die History unverfälschbar. Schlüssel- und Zeitspalten sind ausgeschlossen. Eine geschwärzte Zeile ist nicht automatisch anonym: Kundennummer oder Kombinationen anderer Felder können die Person weiter erkennbar machen.

### Selektiv löschen trotz unveränderlicher History

Einzelne Personen, Versionen oder Spalten lassen sich gezielt entfernen. Das bricht mit dem Grundsatz, dass History nie verändert wird. Die DSGVO kann es trotzdem verlangen, deshalb ist es ein eigener, kontrollierter Weg.

```sql
-- Alle alten Versionen einer Person
DELETE HISTORY FROM contracts WHERE customer_id = 12345 REASON 'DSGVO-2026-0417';

-- Nur Versionen, die in einem Zeitraum ersetzt wurden
DELETE HISTORY FROM contracts WHERE id = 42 AND sys_end < '2020-01-01';

-- Nur eine irrtümlich erfasste Version
DELETE HISTORY FROM contracts WHERE id = 42 AND sys_start = '2026-03-01 09:15+01';

-- Nur den Namen, die Buchung bleibt
REDACT HISTORY customers (name, email) WHERE id = 12345 REASON 'DSGVO-2026-0417';
```

Im Prototyp wirkte sich das so auf Zeitreisen aus:

| Eingriff | `AS OF` vor dem Eingriff | Andere Personen |
| --- | --- | --- |
| Eine Version gelöscht | Person fehlt genau in diesem Zeitraum, davor und danach ist sie da | Unverändert |
| Name geschwärzt | Zeile bleibt mit Betrag, Name ist `NULL` | Unverändert |
| `ERASE` | Person fehlt in allen Ständen | Unverändert |

Regeln:

- **Keine Lücke wird gefüllt.** Nachbarversionen werden nicht verlängert. Sonst behauptet die History einen Wert, der damals nicht galt.
- **Schwärzen geht vor Löschen**, wenn Summen oder Belege erhalten bleiben müssen. Alte Berichte stimmen dann weiter in den Beträgen.
- **Jede Löschung ist nachweisbar.** `pg_history_erasure` hält je Befehl Tabelle, Art, Zeilenzahl, betroffenen Systemzeitraum, Rolle, Zeitpunkt und `REASON` fest. Bedingungswerte stehen nicht darin. `REASON` soll ein Aktenzeichen sein, kein Name.
- **Berichte erkennen es.** `pg_history_complete('contracts', ts)` liefert `false`, wenn für diesen Stand etwas gelöscht oder geschwärzt wurde.
- **Je Tabelle ein Befehl.** Fremdschlüssel lösen in der History keine Kaskade aus. Alle Tabellen einer Person gehören in dieselbe Transaktion.
- **Mindestfrist gewinnt.** Schützt `MINIMUM` eine betroffene Version, schlägt der ganze Befehl fehl und löscht nichts.
- **Vorher prüfen.** `EXPLAIN DELETE HISTORY …` oder ein `SELECT … FOR SYSTEM_TIME ALL` mit derselben Bedingung zeigt den Umfang. Nach dem `COMMIT` gibt es kein Zurück.

**Reihenfolge beachten:** Soll ein Name auch aus der aktuellen Zeile verschwinden, kommt zuerst das `UPDATE`, dann `REDACT HISTORY`. Das `UPDATE` legt nämlich selbst noch eine alte Version mit dem Namen an. Umgekehrt bliebe diese stehen.

### Regeln für `DELETE HISTORY`

- Betroffen sind nur Zeilen der History-Tabelle, nie aktuelle.
- `BEFORE ts` löscht Zeilen mit `sys_end <= ts`. Alle Abfragen `AS OF` ab `ts` liefern danach dasselbe wie vorher.
- `WHERE`, `USING` und `RETURNING` funktionieren wie bei `DELETE`.
- Deckt die Bedingung ganze Partitionen ab und fehlen `WHERE` und `RETURNING`, werden diese Partitionen entfernt statt zeilenweise gelöscht.
- Normales `DELETE`, `UPDATE`, `INSERT` und `TRUNCATE` auf der History-Tabelle sind Fehler, auch für den Eigentümer.

### Aufbewahrung

`HISTORY RETENTION` kennt zwei Grenzen:

- **`MINIMUM`** sperrt `DELETE HISTORY`, `REDACT` und `ERASE` für jüngere Versionen. Ändern darf sie nur, wer das Recht `SYSTEM VERSIONING` hat.
- **`MAXIMUM`** löscht ältere Versionen automatisch durch einen Hintergrundprozess. Standard ist „aus“.
- **`ALIGN YEAR`** zählt ab dem Ende des Kalenderjahres. So beginnt etwa die Frist nach [§ 147 AO](https://www.gesetze-im-internet.de/ao_1977/__147.html): 10 Jahre für Bücher und Abschlüsse, 8 Jahre für Buchungsbelege, 6 Jahre für übrige Unterlagen.

Die Fristen zählen ab `sys_end`. Hängt eine gesetzliche Frist an einem anderen Datum, muss die Anwendung mit `WHERE` löschen.

Automatische Löschregeln müssen monoton sein: Was heute löschbar ist, muss es morgen auch sein. `sys_end` älter als zehn Jahre erfüllt das. „Kunde ist gerade inaktiv“ erfüllt es nicht, denn der Kunde kann zurückkommen. `MAXIMUM` lässt deshalb nur Fristen zu, keine freien Bedingungen. Die Unterscheidung stammt von Snodgrass (Kapitel 9.5).

Art. 17 DSGVO verlangt Löschung, macht aber Ausnahmen, etwa für gesetzliche Pflichten und Rechtsansprüche ([Text](https://dsgvo-gesetz.de/art-17-dsgvo/)). Die Mindestfrist bildet genau diesen Vorrang technisch ab.

### Was nach der Löschung noch übrig ist

| Ort | Befund | Maßnahme |
| --- | --- | --- |
| `pg_stats` | Im Test stand der gelöschte Name nach `VACUUM` weiter in der Statistik | `ERASE` und `DELETE HISTORY` stoßen `ANALYZE` an |
| Tote Zeilen | Bleiben bis `VACUUM` in der Datei | `VACUUM` im selben Wartungsschritt |
| Gelöschte Spalten | Nach `DROP COLUMN` stand der Wert im Test weiter in der Datei, erst `VACUUM FULL` entfernte ihn | `DROP COLUMN … DROP HISTORY` schreibt beide Tabellen neu |
| WAL und WAL-Archiv | Enthält alte Werte | Archivfrist festlegen |
| Backups | Rückspielen bringt gelöschte Daten zurück | Löschliste außerhalb der Datenbank führen und nach jedem Restore erneut anwenden |
| Logische Abonnenten | Eigene Kopie | Löschung wird repliziert, siehe „Replikation“ |
| Server-Log | Kann Werte aus `WHERE` enthalten | Protokoll ohne Bedingungswerte |

Backups und Aufbewahrungsfristen gehören auch zu den Schwachpunkten, die der Europäische Datenschutzausschuss 2026 bei 764 geprüften Verantwortlichen fand ([Bericht](https://www.edpb.europa.eu/news/edpb-identifies-challenges-hindering-the-full-implementation-of-the-right-to-erasure_fr)).

### Protokoll

Jeder Befehl schreibt mit `log_history_changes = on` einen Eintrag ins Server-Log: Rolle, Tabelle, Zeitpunkt, Zeilenzahl, Befehlsart. Die Werte der Bedingung fehlen bewusst, denn `customer_id = 12345` ist selbst personenbezogen. Der dauerhafte Nachweis steht in `pg_history_erasure`. Zusätzlich gibt es Statement-Trigger `AFTER DELETE HISTORY` für ein eigenes Protokoll.

### Versionierung aussetzen

`SUSPEND` ist für Massenänderungen gedacht, die bewusst keine History erzeugen sollen.

1. `SUSPEND` nimmt eine exklusive Sperre und trägt Rolle und Beginn in `pg_versioning_gap` ein.
2. Änderungen setzen `sys_start` weiter auf die aktuelle Zeit, schreiben aber keine alte Version.
3. `RESUME` trägt das Ende ein.
4. `AS OF` vor dem Ende der Lücke gibt die Warnung `history is incomplete` aus.

Dadurch fehlen geänderte Zeilen in alten Ständen. Sie erscheinen nicht mit falschem Wert. Für den Import alter Bestände ist `SUSPEND` unnötig, dafür gibt es `OVERRIDING SYSTEM VALUE`.

## Privilegien

Drei neue Tabellenrechte trennen Lesen, Löschen und Steuern der History. Normale Rechte auf die Tabelle geben keinen Zugriff auf alte Versionen.

```sql
GRANT SELECT HISTORY    ON contracts TO revision;
GRANT DELETE HISTORY    ON contracts TO datenschutz;
GRANT SYSTEM VERSIONING ON contracts TO dba_wartung;
```

| Aktion | Nötige Rechte |
| --- | --- |
| `SELECT` ohne Systemzeit | `SELECT` |
| `SELECT … FOR SYSTEM_TIME`, Session-Zeitreise | `SELECT` und `SELECT HISTORY` |
| `UPDATE`, `DELETE` auf versionierter Tabelle | Wie bisher; die History schreibt das System |
| `UPDATE … FOR PORTION OF` | `UPDATE` auf die gesetzten und auf die Periodenspalten; kein `INSERT` für Restzeilen |
| `DELETE HISTORY`, `REDACT HISTORY` | `DELETE HISTORY`; mit `WHERE` auch `SELECT HISTORY` |
| `ERASE` | `DELETE` und `DELETE HISTORY` |
| `SUSPEND`, `RESUME`, `DROP SYSTEM VERSIONING`, `HISTORY RETENTION` | `SYSTEM VERSIONING` und Eigentum an der Tabelle |
| `OVERRIDING SYSTEM VALUE` für Systemspalten | `INSERT` und `SYSTEM VERSIONING` |

### Regeln

- **Eigentümer:** Er erhält `DELETE HISTORY` und `SYSTEM VERSIONING` nicht automatisch. Er kann sie sich selbst geben, dieser Schritt steht dann im Katalog und im Log.
- **Echte Trennung:** Produktivtabellen gehören einer Rolle ohne Login. Sonst bleibt die Trennung eine Hürde, keine Grenze.
- **Superuser:** Dürfen alles. Technisch lässt sich das nicht verhindern, nur extern protokollieren.
- **`DROP TABLE`:** Schlägt fehl, solange `MINIMUM` noch Versionen schützt.
- **`GRANT ALL`:** Enthält die drei Rechte nicht. Sonst bekämen bestehende Skripte still das Löschrecht.
- **Spaltenrechte:** `SELECT HISTORY` lässt sich auf Spalten begrenzen, wie `SELECT`.
- **`pg_read_all_data`:** Umfasst keine History. Dafür gibt es die neue Rolle `pg_read_all_history`, die auch `pg_dump` braucht.
- **Row Level Security:** Policies der Tabelle gelten auch für alte Versionen. `CREATE POLICY … FOR HISTORY` überschreibt sie dort.

SQL Server verlangt für alte Versionen ebenfalls ein eigenes [Leserecht](https://learn.microsoft.com/en-us/sql/relational-databases/tables/temporal-table-security), MariaDB ein eigenes [Löschrecht](https://mariadb.com/kb/en/system-versioned-tables/).

### Technik

`AclMode` hat 32 Bit für Rechte, davon sind 15 belegt. Die neuen Rechte bekommen die Kürzel `h` (SELECT HISTORY), `H` (DELETE HISTORY) und `v` (SYSTEM VERSIONING).

## Schemaänderungen

`ALTER TABLE` wirkt auf beide Tabellen in einer Transaktion. Wo das alte Versionen verfälschen oder vernichten würde, bricht der Befehl ab und nennt die nötige Zusatzangabe.

| Befehl | Haupttabelle | History |
| --- | --- | --- |
| `ADD COLUMN c DEFAULT x` | Neuer Wert `x` | Spalte mit `NULL`, nicht `x`. Sonst behaupten alte Zeilen einen Wert, den es nie gab (im Prototyp gesehen). |
| `DROP COLUMN c` | – | Fehler ohne `KEEP HISTORY` oder `DROP HISTORY` |
| `DROP COLUMN c KEEP HISTORY` | Entfernt | Bleibt, nur direkt über die History-Tabelle lesbar |
| `DROP COLUMN c DROP HISTORY` | Entfernt | Entfernt und Datei neu geschrieben; braucht `DELETE HISTORY` |
| `RENAME COLUMN` | Umbenannt | Umbenannt |
| `ALTER COLUMN TYPE … USING` | Umgewandelt | Mit demselben Ausdruck umgewandelt; scheitert eine alte Zeile, scheitert der Befehl |
| `SET NOT NULL`, `ADD CHECK`, `ADD FOREIGN KEY` | Gilt | Gilt nicht |
| `TRUNCATE` | Fehler | Fehler; für die History gibt es `DELETE HISTORY` |
| `DROP TABLE` | Entfernt | Entfernt, sofern keine Mindestfrist läuft |
| `CREATE TABLE … (LIKE …)` | Kopiert Struktur | Neue, leere History mit `INCLUDING VERSIONING` |
| `ATTACH` / `DETACH PARTITION` | Erlaubt, wenn beide Seiten versioniert sind | Eine gemeinsame History je Wurzeltabelle |

MariaDB und SQL Server lehnen `TRUNCATE` auf versionierten Tabellen ebenfalls ab.

### Bestehende Tabelle bitemporal machen

```sql
ALTER TABLE contracts ADD PERIOD FOR valid_time (valid_from, valid_to);
ALTER TABLE contracts ADD PRIMARY KEY (id, valid_time WITHOUT OVERLAPS);
ALTER TABLE contracts ADD SYSTEM VERSIONING;
```

- `sys_start` wird für alle Zeilen der Zeitpunkt der Umstellung. Das heißt ehrlich: „bekannt seit mindestens jetzt“. Die Tabelle wird dafür nicht neu geschrieben.
- Fehlen Gültigkeitsspalten, legt man sie vorher mit `'-infinity'` und `'infinity'` an.
- `ADD PERIOD` prüft vorhandene Zeilen auf `NULL` und `valid_from >= valid_to`. `NOT VALID` verschiebt die Prüfung.
- Ein bisheriger `PRIMARY KEY (id)` muss vorher weichen. Fremdschlüssel darauf müssen auf `PERIOD` umgestellt werden oder auf eine eigene Stammtabelle zeigen.

### Übernahme aus Db2

| Db2 | PostgreSQL |
| --- | --- |
| `PERIOD BUSINESS_TIME (a, b)` | `PERIOD FOR business_time (a, b)` |
| `PERIOD SYSTEM_TIME (a, b)` | `PERIOD FOR SYSTEM_TIME (a, b)` |
| `ADD VERSIONING USE HISTORY TABLE h` | `ADD SYSTEM VERSIONING (HISTORY TABLE h)` |
| Ende `9999-12-31` oder `9999-12-30` | `'infinity'` |
| `TIMESTAMP(12)` | Auf Mikrosekunden kürzen; danach auf Zeilen mit Dauer null prüfen |
| `CURRENT TEMPORAL SYSTEM_TIME` | `default_system_time` |
| `ON DELETE ADD EXTRA ROW` | Nicht übernommen, siehe „Offene Entscheidungen“ |

## Eingriffe in den Core

Der größte Eingriff liegt in `nodeModifyTable.c` und im Planner. Heap, Snapshots und Vacuum bleiben unberührt.

### Catalog

| Objekt | Inhalt |
| --- | --- |
| `pg_period` (neu) | Tabelle, Name, Spalten für Beginn und Ende, Range-Typ, Art (`a` = Gültigkeit, `s` = System) |
| `pg_system_versioning` (neu) | Haupttabelle, History-Tabelle, Periode, Zustand, Mindest- und Höchstfrist, Konfliktregel |
| `pg_versioning_gap` (neu) | Tabelle, Beginn, Ende, Rolle einer Aussetzung |
| `pg_class.relversioning` (neu) | `n` normal, `v` versioniert, `h` History; schneller Test im Relcache |
| `pg_attribute.attgenerated` | Neue Werte für `ROW START` und `ROW END` |
| `pg_attribute.attinvisible` (neu) | Spalte fehlt in `SELECT *` und `INSERT` ohne Spaltenliste |
| `pg_attribute.attversioned` (neu) | `false` für `WITHOUT SYSTEM VERSIONING` |
| `pg_depend` | History hängt intern an der Haupttabelle |

Dazu kommen die Tabelle pg\_history\_erasure für Löschnachweise, die Views `information_schema.periods` und `key_period_usage` sowie `pg_stat_history` mit Zeilenzahl, Größe und ältester Version.

### Parser und Analyse

- **Konflikt um `FOR`:** Hinter einem Tabellennamen kann `FOR` eine Zeitklausel oder `FOR UPDATE` einleiten. Der Lexer liefert vor `UPDATE`, `NO`, `SHARE`, `KEY` und `READ` ein eigenes Token. Stellen wie `substring(x FROM 1 FOR key)` nehmen beide Tokens an.
- **Keine neuen reservierten Wörter:** `SYSTEM_TIME`, `HISTORY`, `VERSIONING` und `OVERLAPPING` bleiben als Namen nutzbar. Das ist mit `gram.y` noch zu bestätigen.
- **Knoten:** `RangeTblEntry` bekommt eine Liste `TemporalSpec` mit Periode, Art und Grenzen.
- **Grenzen:** Ausdrücke dürfen Parameter und `STABLE`-Funktionen enthalten, aber keine Spalten. Sie werden einmal je Statement ausgewertet.
- **Views:** Der Rewriter reicht Zeitklauseln an die Tabellen in der View weiter.

### Perioden

`PERIOD FOR valid_time (valid_from, valid_to)` erzeugt eine unsichtbare, gespeicherte Range-Spalte. Den gleichen Weg sieht das [PostgreSQL-Wiki](https://wiki.postgresql.org/wiki/SQL2011Temporal) vor. GiST, `WITHOUT OVERLAPS` und Fremdschlüssel arbeiten dann unverändert weiter. Virtuelle Spalten scheiden aus, weil PG 19 sie nicht indizieren kann. Eine `daterange` kostet rund 14 Byte je Zeile, eine `tstzrange` rund 22.

### Planner

1. Ohne Zeitklausel bleibt der Plan unverändert.
2. Mit `FOR SYSTEM_TIME` wird die Tabelle wie bei Vererbung zu einem `Append` aus Haupt- und History-Tabelle.
3. Die Zeitbedingungen werden normale Filter. Indexauswahl und Partition Pruning greifen ohne Sonderfall.
4. `sys_end` ist in der Haupttabelle immer `'infinity'` und wird dort nicht gespeichert.
5. Für `sys_end > t` braucht der Planner eigene Selektivität, sonst unterschätzt er alte Stände.
6. Gesetzte Session-Zeitreise gehört zum Schlüssel des Plan-Caches.

### Executor

- Die Systemzeit wird einmal je Transaktion vergeben, beim ersten Schreiben in eine versionierte Tabelle. `pg_system_time()` liefert sie. Ein später Zeitpunkt verringert Konflikte mit anderen Transaktionen.
- `sys_start` wird nach den `BEFORE`-Triggern gesetzt. Trigger können den Wert also nicht verändern.
- Alte Versionen werden je Statement gesammelt und mit `table_multi_insert` geschrieben.
- Trigger, Constraints und Policies laufen beim Schreiben der History nicht.
- `PGPROC` bekommt ein Feld mit der vergebenen Systemzeit. Daraus berechnet sich der stabile Horizont, einschließlich vorbereiteter Transaktionen.

### Welche Uhrzeit bekommt eine Transaktion?

Das ist die schwierigste Grundsatzfrage der Systemzeit. Der Standard überlässt sie der Datenbank ([Kulkarni und Michels](https://sigmodrecord.org/publications/sigmodRecord/1209/pdfs/07.industry.kulkarni.pdf)). Die Forschung zeigt, dass keine Lösung alle Wünsche erfüllt ([Torp, Jensen und Snodgrass](https://homes.cs.aau.dk/~csj/Thesis/pdf/chapter40.pdf)).

| Zeitpunkt | Vorteil | Nachteil |
| --- | --- | --- |
| Beginn der Transaktion | Sofort bekannt | Viele Konflikte; lange Läufe schreiben scheinbar in die Vergangenheit |
| Erstes Schreiben (gewählt) | Sofort bekannt, weniger Konflikte; auch Db2 und SAP HANA machen es so | Ältere Stände können sich noch ändern, bis alle früheren Schreiber fertig sind |
| Commit | Alte Stände sind sofort endgültig | Während der Transaktion unbekannt; alle Zeilen müssen nachträglich gestempelt werden |

Die Wahl fällt auf das erste Schreiben, abgesichert durch drei Regeln:

1. Gleiche Zeile, spätere fremde Zeit: `40001`.
2. Elternzeile mit späterer Zeit als das Kind: `40001`.
3. Berichte lesen nur bis `pg_system_time_horizon()`.

Commit-Zeit wäre in PostgreSQL auch mit `track_commit_timestamp` nicht exakt: Die Reihenfolge der Commits kann von der Reihenfolge abweichen, in der Transaktionen [sichtbar werden](https://aws.amazon.com/blogs/database/understanding-transaction-visibility-in-postgresql-clusters-with-read-replicas/). An einer Lösung über Commit Sequence Numbers wird [noch gearbeitet](https://www.postgresql.org/message-id/5089ca5a7597fdde2200de1d84bc1100b28a1893.camel@j-davis.com). Kommt sie, lässt sich die Systemzeit darauf umstellen, ohne die Syntax zu ändern.

### Lehren aus dem zurückgezogenen Patch

Eine Prüfung im September fand 14 Fehler in `FOR PORTION OF` ([Liste](http://www.mail-archive.com/pgsql-hackers@lists.postgresql.org/msg237842.html)). Diese Regeln decken die wichtigsten ab:

| Fehler | Regel hier |
| --- | --- |
| Klausel wird bei Views mit `DO INSTEAD`-Regel still ignoriert | Fehler |
| `BEFORE INSERT`-Trigger mit `NULL` verwirft Restzeilen | Fehler, weil sonst Daten außerhalb der Portion verschwinden |
| Grenzen werden je Zeile mehrfach berechnet | Einmal je Statement |
| `EXPLAIN` führt Funktionen aus oder scheitert an `NULL` | Auswertung erst beim Start der Ausführung |
| `AFTER ROW`-Trigger feuern mitten im Statement | Alle Trigger der Restzeilen laufen am Ende des Statements |
| Statement-Trigger feuern je Restzeile oder auf der falschen Tabelle | Einmal je Statement, auf der Zieltabelle |
| Parameter ohne Typ (`FROM $1`) scheitern | Typ folgt aus der Periode |

### Storage

Die History ist eine normale Heap-Tabelle mit `fillfactor = 100`. Neue Zeilen kommen in der Reihenfolge von `sys_end`. Simon Riggs hätte Versionierung lieber in der [Table-Access-Methode](https://www.postgresql.org/message-id/335B3EDC-ACCD-4312-9783-C2F8FB083D80%40yesql.se) gesehen. Die getrennte Tabelle hält diesen Weg offen: Die History kann später eine spaltenorientierte Methode nutzen.

Alte MVCC-Versionen aufzuheben, statt sie zu kopieren, wäre keine Alternative. Dann wären gezieltes Löschen einzelner Personen, Schemaänderungen und das Einfrieren von Transaktionsnummern kaum lösbar.

## Performance

Aktuelle Abfragen bleiben so schnell wie bisher, weil sie die History nicht lesen. Änderungen kosten im Prototyp rund das Doppelte an WAL und das Zwei- bis Vierfache an Zeit.

| Messung | Ergebnis |
| --- | --- |
| Ein Schlüssel, aktuell | 0,05 ms |
| Ein Schlüssel, `AS OF 2020` | 0,14 ms |
| Ganze Tabelle, aktuell | 9 ms |
| Ganze Tabelle, `AS OF 2025` mit BRIN | 35 ms |
| Ganze Tabelle, `AS OF 2025` mit Jahrespartitionen | 33 ms |
| Ganze Tabelle, `AS OF 2020` ohne / mit Partitionen | 85 / 79 ms |
| `UPDATE` von 200.000 Zeilen ohne History | 188–245 ms, 49–50 MB WAL |
| `UPDATE` von 200.000 Zeilen mit History | 526–747 ms, 90–105 MB WAL |

Messaufbau: PostgreSQL 16, 2 CPU-Kerne, 200.000 aktuelle Zeilen und 2 Millionen alte Versionen im Cache. Lesewerte sind Mediane aus fünf Läufen. Die History schrieb ein Statement-Trigger; für den Core ist weniger Aufwand zu erwarten, das ist nicht gemessen.

### Folgerungen

- **Standardindizes der History:** B-Baum auf Schlüssel plus `sys_end` und BRIN auf `sys_end`. Im Test belegten sie 60 MB und 24 kB bei 100 MB Daten.
- **Kein Index auf `sys_start` der Haupttabelle.** Er würde HOT-Updates verhindern. Im Test blieben alle 600.000 Updates HOT.
- **Partitionierung nach `sys_end`** hilft vor allem beim Löschen: Zwei Jahrespartitionen waren in 4 ms entfernt. Abfragen auf alte Stände profitieren kaum, weil jede jüngere Partition infrage kommt.
- **Ältere Stände ganzer Tabellen** bleiben teuer. Für regelmäßige Berichte lohnt eine materialisierte Sicht je Stichtag.
- **Zeitscheibe über alle Schlüssel in `valid_time`:** zusätzlicher GiST-Index nur auf die Periode. Der Primärschlüssel beginnt mit `id` und hilft hier wenig.

Ein Vergleich von vier Datenbanken mit bitemporalen Daten kam zu ähnlichen Schlüssen. Keine legte von selbst Indizes auf der History an, und kombinierte Zeitindizes brachten kaum Vorteile gegenüber einfachen ([Benchmarking Bitemporal Database Systems](https://websci.informatik.uni-freiburg.de/publications/EDBT2014-Benchmarking-Bitemporal-Database-Systems.pdf/at_download/file)). Für PostgreSQL heißt das: Die zwei Standardindizes werden immer angelegt, weitere nur nach Messung.

### Weniger Versionen

Spalten mit `WITHOUT SYSTEM VERSIONING` lösen keine Version aus, wenn nur sie sich ändern. Das eignet sich für Zähler oder „zuletzt angemeldet“. Ein `UPDATE` ohne Wertänderung erzeugt dagegen eine Version; wer das nicht will, nutzt `suppress_redundant_updates_trigger()`.

### Partitionen anlegen

Ein Hintergrundprozess legt Partitionen im Voraus an. Eine Default-Partition fängt Zeilen auf, falls er ausfällt. Das schreibende Statement legt nie selbst Partitionen an, denn die nötigen Sperren könnten Deadlocks auslösen.

## Replikation, Backup und Upgrade

History gehört immer dazu: in Dumps, in der Replikation und beim Upgrade. Wer sie weglassen will, muss das ausdrücklich angeben.

### Replikation

- **Physisch:** funktioniert ohne Änderung. `AS OF` läuft auch auf dem Standby.
- **Logisch:** Veröffentlicht werden Haupt- und History-Tabelle zusammen. Der Abonnent übernimmt die Systemzeiten des Senders und schreibt keine eigene History.
- **Ohne History:** `CREATE PUBLICATION … WITH (publish_history = false)`. Der Abonnent kann dann selbst versionieren, aber mit eigenen Zeiten.
- **Löschungen:** `DELETE HISTORY`, `REDACT` und `ERASE` werden mitrepliziert. Bei `publish_history = false` erscheint eine Warnung, dass Kopien bleiben.
- **Eindeutigkeit der History:** Schlüssel, `valid_from` und `sys_start` zusammen sind eindeutig und dienen als `REPLICA IDENTITY`.

SQL Server zeigt, warum die Zeiten mitkommen müssen: Dort tragen Zeilen beim Empfänger die Startzeit des [Verteilungsagenten](https://learn.microsoft.com/en-us/sql/relational-databases/tables/temporal-table-considerations-and-limitations).

### Backup und Restore

1. `pg_dump` sichert beide Tabellen. `--no-history` lässt die History weg.
2. `pg_restore` lädt beide Tabellen mit `COPY` und verbindet sie erst danach mit `ADD SYSTEM VERSIONING (HISTORY TABLE …)`.
3. Dabei prüft es: gleiche Spalten, `sys_start < sys_end`, keine Überlappung je Schlüssel.
4. `pg_check_versioning('contracts')` führt dieselbe Prüfung jederzeit aus.

MariaDB verlor bis Version 10.11 die History beim [Dump](https://mariadb.com/kb/en/system-versioned-tables/). Deshalb ist die Sicherung hier der Standard.

Point-in-Time-Recovery setzt beide Zeiten gemeinsam zurück. Danach muss die externe Löschliste erneut angewendet werden.

### Upgrade

- `pg_upgrade` übernimmt beide Tabellen ohne Umschreiben. Das Speicherformat ändert sich nicht.
- Vorhandene Trigger-Lösungen und die Erweiterungen `periods` und `temporal_tables` lassen sich über `ADD SYSTEM VERSIONING (HISTORY TABLE …)` übernehmen. Ihre Trigger müssen vorher entfernt werden.
- Range-Spalten mit `WITHOUT OVERLAPS` aus PG 18 und 19 bleiben gültig.

## Risiken

Das größte Risiko ist die Parallelität. Daran ist `FOR PORTION OF` in PG 19 gescheitert.

| Risiko | Folge | Gegenmaßnahme |
| --- | --- | --- |
| Parallele Änderungen verlieren Daten | Falsche Verträge ohne Fehlermeldung | `40001` statt stillem Verlust; Isolationstests vor jedem anderen Patch |
| Viele `40001`-Fehler bei langen Läufen | Batch bricht oft ab | `ADJUST` je Tabelle, kurze Transaktionen, Systemzeit erst beim ersten Schreiben |
| `ADJUST` verschiebt Zeiten | Eine Transaktion hat mehrere Zeitstempel; `AS OF` kann sie halb zeigen | Nicht Standard, Warnung je Anpassung |
| Berichte auf sehr junge Stände ändern sich | Zwei Läufe, zwei Ergebnisse | `pg_system_time_horizon()` |
| Offene Änderung überschreibt Planung | Künftige Anlagen gehen verloren | `UNTIL CHANGED` und Hinweis in der Dokumentation |
| History wächst unbegrenzt | Speicher, Vacuum, Datenschutz | Höchstfrist, Partitionen, `pg_stat_history` |
| Eigentümer schaltet Versionierung ab | Lücke in der Nachweiskette | Eigenes Recht, Lückenprotokoll, Eigentümer ohne Login |
| Löschung bleibt unvollständig | Daten in Backup, WAL, Statistik | Löschliste, Archivfristen, `ANALYZE` und `VACUUM` |
| `FOR` macht die Grammatik mehrdeutig | Bestehende Abfragen brechen | Eigenes Token, Regressionstests über alle `FOR`-Stellen |
| Umfang der Serie | Review dauert, einzelne Teile werden zurückgezogen | Jeder Patch ist allein nutzbar |
| Unsichtbare Spalten überraschen Werkzeuge | ORMs und Treiber sehen andere Spalten | Kennzeichnung in `information_schema`, Test mit JDBC |

## Umsetzung

Die Serie besteht aus neun Patches auf dem Stand von PG 19. Die Patches 4 bis 7 gehören in dieselbe Version, damit nie History entsteht, die sich nicht lesen, löschen oder sichern lässt.

*Diagram: Alles rund um History baut auf Patch 4 auf (Patch-Serie · 9 Patches mit Abhängigkeiten)*

1 FOR PORTION OF · mit 40001 statt Verlust\
2 PERIOD · Katalog, unsichtbare Spalten\
3 Fremdschlüssel · CASCADE, SET NULL, RESTRICT\
4 Systemversionierung · History, Konfliktregel\
8 Temporale Joins · dazu Aggregation\
5 Zeitreisen · beide Achsen, Session\
6 Rechte und Löschen · DELETE HISTORY, REDACT, ERASE\
7 Dump und Replikation · inklusive History\
9 Fristen, Partitionen · mit Hintergrundprozess

| Patch | Fertig, wenn |
| --- | --- |
| 1 `FOR PORTION OF` | Der Zufallstest aus „Einpassen bei Überschneidungen“ läuft mit mehreren Sitzungen; Isolationstests ohne verlorene Änderung laufen, auch für `DELETE`; die 14 bekannten Fehler haben Regressionstests |
| 2 `PERIOD` | `PERIOD` und Range-Spalte verhalten sich in allen Constraints gleich |
| 3 Fremdschlüssel | Jede Aktion teilt das Kind korrekt, auch bei mehreren Elternzeilen |
| 4 Systemversionierung | Alle Randfälle der Systemzeit laufen als Test; Tabellen ohne Versionierung werden nicht messbar langsamer |
| 5 Zeitreisen | Vergleich mit einer unabhängigen Kopie je Stand ergibt keine Abweichung |
| 6 Rechte und Löschen | Ohne neues Recht gelingt kein Zugriff, auch nicht dem Eigentümer; selektives Löschen lässt andere Zeilen unverändert |
| 7 Dump und Replikation | Dump, Restore, `pg_upgrade` und Abonnent liefern identische `AS OF`-Ergebnisse |
| 8 Temporale Joins | Zufallstest Tag für Tag ergibt keine Abweichung |
| 9 Fristen, Partitionen | Ausfall des Hintergrundprozesses verhindert kein Schreiben |

### Zuordnung der einzelnen Funktionen

Vor Patch 1 steht ein Vorversuch ohne fertigen Code: Er klärt, ob die Grammatik ohne neue reservierte Wörter und ohne Konflikte in `gram.y` passt.

| Patch | Enthält außerdem |
| --- | --- |
| 1 | `UNTIL CHANGED`, danach `ON OVERLAP`; Fehler `21000` bei mehreren Quellzeilen in `UPDATE … FROM` |
| 2 | `INVISIBLE`, Views in `information_schema` |
| 3 | `WITHOUT GAPS`, Prüfung am Ende des Statements |
| 4 | `pg_system_time()`, `pg_system_time_horizon()`, `TIME CONFLICT`, `WITHOUT SYSTEM VERSIONING`, `SUSPEND` und `RESUME`, Schemaänderungen, Schutz der History vor direkten Schreibzugriffen |
| 5 | `FOR SYSTEM_TIME`, `FOR valid_time`, `FOR PORTION OF` in `SELECT`, Views, Session-Zeitreise |
| 6 | `REASON`, `pg_history_erasure`, `pg_history_complete()`, `REDACT HISTORY`, `ERASE`, Policies `FOR HISTORY` |
| 7 | `OVERRIDING SYSTEM VALUE` für Systemspalten, `pg_check_versioning()`, `publish_history` |
| 8 | `OVERLAPPING PERIOD`, `GROUP BY … PERIOD`; zuerst nur als Umschreibung in normales SQL |
| 9 | `HISTORY RETENTION`, `ALIGN YEAR`, `PARTITION BY SYSTEM_TIME`, `pg_stat_history` |

### Kurzauftrag zum Weitergeben

Dieser Text ersetzt den ursprünglichen Prompt, zusammen mit dieser Spezifikation.

```text
Du bist PostgreSQL-Core-Entwickler. Basis ist der Quellcode von PostgreSQL 19
(Zweig REL_19_STABLE). Setze die beiliegende Spezifikation "Native Bitemporalität
für PostgreSQL 19" als Patch-Serie 1 bis 9 um, in der Reihenfolge des Diagramms.

Beachte:
- FOR PORTION OF ist in PG 19 NICHT enthalten (am 15.09.2026 entfernt).
  Verlorene Änderungen unter READ COMMITTED sind nicht zulässig, Konflikte
  enden mit SQLSTATE 40001.
- PG 19 hat WITHOUT OVERLAPS und temporale Fremdschlüssel nur mit NO ACTION.
- MVCC, Snapshots und Heap-Format bleiben unverändert.
- History ist eine eigene Tabelle. Sie kann gelesen, selektiv gelöscht und
  geschwärzt werden, aber nie inhaltlich geändert.
- Zukünftige Gültigkeit ist erlaubt, zukünftige Systemzeit nicht.

Je Patch lieferst du: Code, Regressions- und Isolationstests, Dokumentation und
eine kurze Begründung der Entwurfsentscheidungen. Schreibe zuerst die Tests zu den
Tabellen in "Randfälle" und "Einpassen bei Überschneidungen". Kennzeichne jede Abweichung von der Spezifikation
und jede Annahme. Beginne mit Patch 1 und warte danach auf Freigabe.
```

## Offene Entscheidungen

Jede Zeile nennt den Vorschlag, der ohne Widerspruch gilt.

| Frage | Vorschlag |
| --- | --- |
| Welche Regel gilt bei Zeitkonflikten als Standard? | `ERROR`. `ADJUST` nur auf Wunsch je Tabelle. |
| Soll ein `UPDATE` ohne `FOR PORTION OF` ab heute wirken, wie in XTDB? | Nein. Es ändert den ganzen Zeitraum der Zeile, wie im Standard. |
| Soll „wer hat geändert“ zur History gehören? | Später. Db2 löst es mit berechneten Spalten und einer Zusatzzeile beim Löschen. Bis dahin eine normale Spalte per Trigger füllen. |
| Soll `MERGE` eine Portion unterstützen? | Später. Bis dahin ON OVERLAP REPLACE oder `DELETE FOR PORTION OF` und `INSERT` in einer Transaktion. |
| Mehr als eine Gültigkeitsperiode je Tabelle? | Im Katalog möglich, in Version 1 auf eine begrenzt. |
| Temporaler Join als `OVERLAPPING PERIOD` oder als Schlüsselwort vor `JOIN`? | `OVERLAPPING PERIOD`. Es kollidiert nicht mit Alias-Namen. |

### Bewusst nicht enthalten

- **Zukünftige Systemzeit.** Johnston schlägt vor, Einträge schon heute für einen späteren Wissensstand vorzumerken. Das widerspricht der Regel, dass die Systemzeit nur festhält, was die Datenbank tatsächlich wusste. Entwürfe gehören in eine eigene Tabelle oder bekommen ein Statusfeld.
- **Automatisches Coalescing beim Schreiben.** Zusammengefasste Zeilen hätten verschiedene `sys_start`. Eine davon ginge verloren.
- **Erlaubte Zustandsübergänge,** etwa „storniert“ nach „aktiv“. Celko löst das mit einer Hilfstabelle und Fremdschlüsseln. Das geht ohne Änderung am Core.
- **Temporale Constraints mit freien Bedingungen.** Snodgrass nutzt dafür `CREATE ASSERTION`, das PostgreSQL nicht kennt.

## Quellen

Der Text der ISO-Norm lag nicht vor. Aussagen zum Standard stützen sich vor allem auf das Paper von Kulkarni und Michels, zwei IBM-Autoren, die die temporalen Funktionen von SQL:2011 beschreiben.

- **PostgreSQL 19:** [Temporale Tabellen](https://www.postgresql.org/docs/19/ddl-temporal-tables.html), [Release Notes](https://www.postgresql.org/docs/19/release-19.html), [Ankündigung](https://postgresql.org/about/news/postgresql-19-released-3449)
- **Rückzug von `FOR PORTION OF`:** [Commit-Mail](http://www.mail-archive.com/pgsql-committers@lists.postgresql.org/msg49053.html), [Diskussion](https://www.postgresql.org/message-id/62bf70cc-dc33-4188-8070-a8c177bb61de%40eisentraut.org), [Review](http://www.mail-archive.com/pgsql-hackers@lists.postgresql.org/msg238549.html), [Fehlerliste](http://www.mail-archive.com/pgsql-hackers@lists.postgresql.org/msg237842.html)
- **Frühere Versionierungs-Patches:** [Commitfest 2316](https://commitfest.postgresql.org/29/2316), [Kritik](https://www.postgresql.org/message-id/d56b4e27-deab-62ac-1d5f-7710b3afefd4%40postgresfriends.org)
- **Projekt-Wiki:** [SQL2011Temporal](https://wiki.postgresql.org/wiki/SQL2011Temporal)
- **Zeitkonflikte in Db2:** [`systime_period_adj`](https://www.ibm.com/docs/en/SSHRBY/com.ibm.db2.luw.admin.config.doc/doc/r0058934.html)
- **Temporale Joins:** [Jungwirth](https://illuminatedcomputing.com/posts/2024/07/temporal-ops/), [`ALIGN` und `NORMALIZE`](https://www.postgresql.org/message-id/CALNdv1h7TUP24Nro53KecvWB2kwA67p%2BPByDuP6_1GeESTFgSA%40mail.gmail.com), [Teradata](https://docs.teradata.com/r/3DafgTXkYQcuFo1UwxUtiQ/hqI44nCqK55GjajjmV6Zbg)
- **Standard:** [Kulkarni und Michels, Temporal features in SQL:2011](https://doi.org/10.1145/2380776.2380786) ([Volltext](https://sigmodrecord.org/publications/sigmodRecord/1209/pdfs/07.industry.kulkarni.pdf))
- **Recht:** [Art. 17 DSGVO](https://dsgvo-gesetz.de/art-17-dsgvo/), [§ 147 AO](https://www.gesetze-im-internet.de/ao_1977/__147.html), [EDSA-Bericht](https://www.edpb.europa.eu/system/files/2026-02/edpb_cef-report_2025_right-to-erasure_en.pdf)

### Bücher und Forschung

| Werk | Wie genutzt |
| --- | --- |
| [Snodgrass, Developing Time-Oriented Database Applications in SQL](https://www2.cs.arizona.edu/~rts/tdbbook.pdf) (1999) | Kapitel 5 bis 10 und 12 in Auszügen gelesen |
| Date, Darwen, Lorentzos, Time and Relational Theory (2014) | Buch nicht zugänglich; [Vorlesungsnotizen von Darwen](https://www.dcs.warwick.ac.uk/~hugh/CS319/CS319-Temporal-Data-Notes-1up.pdf) in Auszügen |
| Johnston, Weis, Managing Time in Relational Databases (2010) | Nur [Auszüge beim Verlag](https://www.sciencedirect.com/topics/computer-science/single-clock-tick) |
| Johnston, Bitemporal Data (2014) | Nur [Verlagsseite und Auszüge](https://www.sciencedirect.com/book/monograph/9780124080676/bitemporal-data) |
| Celko, Thinking in Sets (2008) | Buch nicht zugänglich; [Artikel zum selben Thema](https://www.red-gate.com/simple-talk/databases/sql-server/t-sql-programming-sql-server/contiguous-time-periods/) in Auszügen |
| Myrach, Temporale Datenbanken in betrieblichen Informationssystemen (2005) | Nur [Inhaltsverzeichnis und Zusammenfassung](https://link.springer.com/book/10.1007/978-3-322-80059-6) |
| [Dignös, Glavic u. a., Snapshot Semantics for Temporal Multiset Relations](https://arxiv.org/pdf/1902.04938) (2019) | Großteils gelesen |
| [Torp, Jensen, Snodgrass, Effective Timestamping in Databases](https://homes.cs.aau.dk/~csj/Thesis/pdf/chapter40.pdf) | Großteils gelesen |
| [Db2-Leitfaden Temporal Data Management](https://public.dhe.ibm.com/ps/products/db2/info/devWorks_pdfs/Best_practices/DB2BP_Temporal_Data_Management_1012.pdf) (2012) | Gelesen |

Vor einer Einreichung sollten die nicht zugänglichen Bücher gegengelesen werden, vor allem Date, Darwen und Lorentzos zum SQL-Standard und Johnston zur Kritik daran.

Weitere Herstellerquellen stehen in der Vergleichstabelle unter „Ausgangslage“. Einige Seiten, darunter SAP, Teradata und Oracle, wurden nur in Auszügen gelesen.
