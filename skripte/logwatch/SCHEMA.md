# Datenvertrag log-daily.sh → log_triage.py (schema 1)

Datei: `~/logwatch/YYYY-MM-DD.json` (Datum = Lauftag), geschrieben von `~/github/helper/skripte/logwatch/log-daily.sh`
zusätzlich zur bestehenden `YYYY-MM-DD.txt`. Atomar schreiben (tmp + mv), chmod 600. Erzeugung mit `jq`.
Exit-Code von log-daily.sh != 0 nur bei Skriptfehler, nicht bei Befunden. JSON wird auch geschrieben, wenn Collectors scheitern.

```json
{
  "schema": 1,
  "host": "friedl",
  "generated_at": "2026-12-14T07:15:03+01:00",
  "since": "2026-12-13T07:15:00+01:00",
  "collectors": { "<name>": {"status": "ok|error|skipped", "error": null} },

  "containers": {
    "checked": 52,
    "not_running": ["…"],
    "patterns": [{"container": "…", "group": "KRITISCH|MEDIA|PAPERLESS|AI|INFRA|APPS", "count": 3, "pattern": "<normalisiert>", "sample": "<Originalzeile, max 300 Zeichen>", "last_seen": "ISO|null"}],
    "health":   [{"container": "…", "restarts": 0, "health": "healthy|unhealthy|starting|none", "oom_killed": false, "exit_code": 0}]
  },

  "journal": { "patterns": [{"unit": "…", "priority": "err|crit|alert|emerg", "count": 1, "pattern": "…", "sample": "…", "last_seen": "ISO|null"}] },

  "backups": [{
    "source": "duplicati:<job> | paperless-export | paperless-db | db-dump | btrbk:root | btrbk:daten | btrbk:video | btrfs-scrub | btrfs-balance | syncthing-folder:<id> | syncthing-device:<name>",
    "status": "ok|failed|stale|unknown",
    "last_run": "ISO|null", "last_success": "ISO|null", "age_h": 12.3, "threshold_h": 26, "detail": "…"
  }],

  "security": {
    "crowdsec": {"alerts": 12, "top_scenarios": [["crowdsecurity/http-crawl-non_statics", 5]], "top_ips": [["1.2.3.4", 3]]},
    "authelia": {"failed": [{"user": "…", "ip": "…", "count": 2}]},
    "swag":     {"vhosts": [{"vhost": "…", "s401": 0, "s403": 0, "s4xx": 0, "s5xx": 0}], "top_4xx_ips": [["1.2.3.4", 40]]},
    "ssh":      {"accepted": [{"user": "…", "ip": "…", "method": "publickey", "time": "ISO"}], "failed_count": 17},
    "ports":    [{"proto": "tcp|udp", "addr": "0.0.0.0", "port": 22, "process": "sshd"}]
  },

  "names": {
    "ip": {"192.168.1.10": "nas.lan"},
    "syncthing_device": {"ABCDEFG": "Laptop"}
  }
}
```

## Regeln
- `since` = `generated_at` − 24 h. Alle Collector (Docker-Logs, journalctl, SSH, SWAG, CrowdSec) nutzen dasselbe Fenster.
- `last_seen` (containers.patterns, journal.patterns): Zeitpunkt des letzten Auftretens des Musters im Fenster, ISO-8601 mit Offset (lokal, Format wie `generated_at`). Quelle: Docker-Zeitstempel (`docker logs --timestamps`) bzw. `__REALTIME_TIMESTAMP` des Journals. `null`, wenn nicht ermittelbar. Max-Zeitstempel je Muster, zählt nicht zum uniq-Schlüssel.
- `names` (additiv, optional zu verwenden): `ip` = nur private IPv4 (RFC1918), die irgendwo als String im JSON vorkommen, Name per Reverse-DNS (`getent hosts`); ohne Treffer fehlt der Eintrag. `syncthing_device` = Name je Device, Schlüssel = erste 7 Zeichen der Device-ID (nie vollständige ID). Leere Objekte, wenn nichts ermittelbar.
- Collector-Namen (feste Schlüssel): `containers`, `container_health`, `journal`, `paperless`, `db-dump`, `btrbk`, `duplicati`, `btrfs`, `syncthing`, `crowdsec`, `authelia`, `swag`, `ssh`, `ports`.
- `paperless`: Unit-Scope dynamisch – User-Unit (`systemctl --user`), wenn dort geladen, sonst System-Unit (Übergangsphase).
- `db-dump`: User-Unit `db-dump.service` (Result/Exit) + jüngste Dump-Datei unter `~/db-backups/<container>/*.gz` (Alter, Größe > 0). Keine Dump-Datei → failed.
- `btrbk`: System-Units `btrbk-root`, `btrbk-daten`, `btrbk-video` (Result/Exit) + Journal des letzten Laufs: Zeilen mit `ERROR` oder `aborted` → failed. Journal nicht lesbar → Status höchstens unknown.
- Abschluss einer Backup-Unit (`paperless`, `db-dump`, `btrbk`, `btrfs`): Quelle ist `ExecMainExitTimestamp` (systemd). Ist er leer (Unit seit Boot nicht gelaufen; systemd meldet dann nur den Default `Result=success`), wird der letzte Abschluss aus dem persistenten Journal ermittelt: `Finished …` bzw. `Deactivated successfully` = success, `Failed with result` = failed (neuester Marker gewinnt). Im `detail` steht dann „(aus Journal)“, `ExitStatus=n/a`. Fallback-Kette (paperless, db-dump, btrbk): 1) Journal, 2) `LastTriggerUSec` des zugehörigen `.timer` (nur Zeitpunkt des letzten Triggers, kein Ergebnis) → `Result=unknown`, `last_run` gesetzt, `last_success` null, Status `unknown`, `detail` „(nur Timer-Trigger, kein Ergebnis)“. 3) Dump-Datei (nur db-dump): Alter/Größe prüfen den Status, dienen aber nicht als `last_run`. Nichts davon → `last_run` null, Status `unknown`. Ein Status `ok` setzt immer einen Abschluss mit `Result=success` voraus (Journal oder systemd-Zeitstempel). `btrfs-scrub`/`btrfs-balance` nutzen weiterhin den Timer-Zeitpunkt mit systemd-`Result` (kein Journal-Eintrag vorhanden) – offen: der Default `Result=success` ist dort kein Nachweis; Umstellung auf `unknown` wäre eine Statusänderung und ist noch nicht entschieden. Datenvertrag unverändert (keine neuen Felder).
- Fehlt ein Collector-Ergebnis wegen Fehler: Abschnitt leer/Default + `collectors.<name>.status = "error"` mit Kurzgrund.
- `pattern` = Zeile normalisiert: Docker-/ISO-Timestamps, IPv4/IPv6, Hex-IDs (>=8), UUIDs, Zahlen → Platzhalter (`<ts>`, `<ip>`, `<hex>`, `<uuid>`, `<n>`). Zählen (uniq) auf `pattern`, nicht auf Rohzeile. `sample` = eine Originalzeile.
- Grenzen: `sample` und `pattern` max 300 Zeichen (`pattern` vor dem Zählen gekürzt, gleiche Präfixe werden zusammengefasst); max 50 `patterns` pro Container (nach count absteigend); journal max 100 patterns.
- Bestehende Noise-Filter/Gruppen/Fehler-Regex aus log-daily.sh gelten weiter für Container-Logs und journal.
- helper bewertet Backups deterministisch (status), sonst keine Bewertung, kein Vortagsvergleich, kein LLM.
- Schwellwerte (Konstanten oben im Skript): paperless 26 h, db-dump 26 h, btrbk root/daten 26 h, btrbk video 192 h (wöchentlich + Puffer), btrfs 35 d (840 h), syncthing-device 72 h, duplicati = Job-Intervall × 1.5 (aus Duplicati-DB-Schedule; Fallback 36 h).
- Keine Secrets im JSON (Syncthing-API-Key nur im Speicher).

## Konsument (automation-core, scripts/log_triage.py)
- Liest JSON des Lauftags; fehlt sie / schema != 1 → Fehler-Push.
- Delta zum Vortag (patterns, ports, ssh accepted IPs), LLM-Triage, Telegram.
- Harte Regeln unabhängig vom LLM: backups.status != ok → melden; collectors.status == error → melden.
