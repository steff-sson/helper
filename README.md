# Helper
Kleine Hilfsskripte und -programme, die den Alltag (eines Media-Servers) erleichtern und Backups einfacher ermöglichen (siehe [btrbk-home-clients](https://github.com/steff-sson/btrbk-home-clients))

## hooks
Pacman Hooks können vor, während oder nach der Installation von Paketen mit Pacman ausgeführt werden.
### pkglists
Dieser Hook schreibt nach jeder Transaktion eine aktuelle Liste der explizit installierten Pakete (ohne Abhängigkeiten) nach `/home/pkglist.txt` sowie die Liste der AUR-/fremden Pakete nach `/home/pkglist-AUR.txt`.

siehe [archwiki](https://wiki.archlinux.org/title/Pacman#Hooks))
#### Installation

**Klone das Repository**

`git clone https://github.com/steff-sson/helper.git && cd helper`

**Kopiere den Hook für Pacman**

`sudo mkdir /etc/pacman.d/hooks && sudo cp hooks/* /etc/pacman.d/hooks/`

**Lege die eine symbolische Verknüpfung in dein User-Home**

`ln -s /home/pkglist.txt /home/$USER/pkglist.txt`

## configs
### btrfsmaintenance
Konfigurationsdatei für [https://github.com/kdave/btrfsmaintenance](btrfsmaintenance). Hier werden **balance**, **scrub** und **trim** automatisch durchgeführt und in `/etc/default/btrfsmaintenance` konfiguriert.

**Klone das Repository**

`git clone https://github.com/steff-sson/helper.git && cd helper`

**Installiere das AUR-Paket btrfsmaintenance**

`yay btrfsmaintenance`

**Kopiere die Konfigurationsdatei**

`sudo cp configs/btrfsmaintenance /etc/default/`

**Mache notwendige Änderungen an btrfsmaintenance**
(z.B. zu durchsuchenden Pfad und Log-Location)

`sudo nano /etc/default/btrfsmaintenance`

**Aktiviere die Systemd-Timer**

```
sudo systemctl enable btrfs-balance.timer && sudo systemctl enable btrfs-scrub.timer && sudo systemctl enable btrfs-trim.timer
```

***

## Skripte
### dts-convert
Ein Skript, das in einem konfigurierbaren Ordner rekursiv nach `*.mkv`-Dateien sucht, die eine **DTS-, Dolby TrueHD- oder Opus-Tonspur** enthalten, und diese per `ffmpeg` verlustarm in **AC3 (640k)** umwandelt. Alle anderen Tonspuren (AC3, EAC3, AAC) bleiben unverändert. Konvertierte Spuren werden automatisch umbenannt: `Originaltitel (AC3 Reencode)`. Inklusive Logging mit Größenvergleich (Ersparnis in Byte und Prozent).

#### Installation
Das Skript wird über einen Systemd-Timer täglich aufgerufen.

**Klone das Repository**

`git clone https://github.com/steff-sson/helper.git && cd helper`

**Mache notwendige Änderungen an dts-convert.sh**
(z.B. zu durchsuchenden Pfad und Log-Location)

`nano skripte/dts-convert/dts-convert.sh`

**Mache notwendige Änderungen an dts-convert.service**
(z.B. Pfad zu dts-convert.sh)

`nano skripte/dts-convert/dts-convert.service`

**Kopiere den Systemd-Service und -Timer (user-level)**

```
cp skripte/dts-convert/dts-convert.service ~/.config/systemd/user/
cp skripte/dts-convert/dts-convert.timer ~/.config/systemd/user/
```

**Aktiviere den Timer**

```
systemctl --user daemon-reload
systemctl --user enable --now dts-convert.timer
```

### mp3-normalize
Normalisiert MP3-Dateien für den DFPlayer Mini (TonUINO AiO): Nur Dateien mit inkompatiblen Parametern (Bitrate, Sample-Rate, VBR, ID3-Tags, APIC) werden per ffmpeg re-encodiert. xattr-Caching vermeidet Repeat-Scans. Täglicher Systemd-Timer auf `/volume1/daten/Hoerspiele`.

#### Installation

**Klone das Repository**

`git clone https://github.com/steff-sson/helper.git && cd helper`

**Kopiere den Systemd-Service und -Timer (user-level)**

```
cp skripte/mp3-normalize/mp3-normalize.service ~/.config/systemd/user/
cp skripte/mp3-normalize/mp3-normalize.timer ~/.config/systemd/user/
```

**Aktiviere den Timer**

```
systemctl --user daemon-reload
systemctl --user enable --now mp3-normalize.timer
```

**Abhängigkeiten:** `ffmpeg`, `ffprobe`, `python3`, `setfattr`/`getfattr` (optional, für xattr-Caching)

### log-daily / log-weekly

`log-daily.sh` analysiert täglich die Logs aller konfigurierten Docker-Container sowie das systemd-`journalctl` auf Fehler (`error`, `fatal`, `critical`, `exception`, `failed`, `crash`, `panic`, `refused`, `denied`, `killed`, `oom`). Container sind in Gruppen organisiert (KRITISCH, MEDIA, PAPERLESS, AI/VOICE, INFRASTRUKTUR, APPS) – jede Gruppe nutzt einen eigenen **Noise-Filter**, der bekannte, irrelevante Meldungen ausblendet. Das Ergebnis wird als `YYYY-MM-DD.txt` nach `/home/stef/logwatch/` geschrieben.

`log-weekly.sh` fasst die Tages-Reports der letzten 7 Tage zusammen: Tages-Übersicht (sauber / Fehler-Typen), **wiederkehrende Probleme** (Container, die ≥2× in der Woche aufgetaucht sind) sowie **neue Fehler** (nur heute, per `diff` gegen gestern). Output: `weekly-YYYY-WW.txt`.

Beide Skripte sind per Systemd-Timer automatisierbar.

**JSON-Ausgabe (`log-daily.sh`):** Zusätzlich zur `.txt` schreibt `log-daily.sh` die Lauf-Daten als `YYYY-MM-DD.json` nach `~/logwatch/` (chmod 600, atomar). Der Datenvertrag (Schema 1, Collector-Namen, Felder, Schwellwerte) steht in [`skripte/logwatch/SCHEMA.md`](skripte/logwatch/SCHEMA.md). Inhalt: Container-Muster und Health (RestartCount, Health-Status, OOM, ExitCode), journal-Muster, Backup-Status (Paperless, db-dump, btrbk, Duplicati, btrfs, Syncthing), Security (CrowdSec, Authelia, SWAG, SSH, Listening-Ports). Jeder Collector ist fehlertolerant: Scheitert er, steht `collectors.<name>.status = "error"` mit Grund im JSON, der Exit-Code bleibt 0.

- Muster werden vor dem Zählen normalisiert (Timestamps, IPs, Hex-IDs, UUIDs, Zahlen → Platzhalter); `count` bezieht sich auf das Muster, `sample` ist eine Originalzeile.
- Duplicati-Job-DB wird per `docker cp` in ein temporäres Verzeichnis unter `/tmp/` kopiert, read-only gelesen und sofort wieder gelöscht. Der Syncthing-API-Key wird nur innerhalb des Containers gelesen und nicht ausgegeben.
- Konstanten (Schwellwerte, Container-Namen, Pfade) stehen oben im Skript. `LOGWATCH_OUTPUT_DIR` überschreibt das Ausgabeverzeichnis (z. B. für Tests).
- Voraussetzungen: `jq`, `sqlite3`, `gawk`, Docker (User in Gruppe `docker`), `journalctl`, `ss`.

#### Installation

**Klone das Repository**

`git clone https://github.com/steff-sson/helper.git && cd helper`

**Mache notwendige Änderungen an `log-daily.sh`**
(Container-Gruppen, Noise-Filter, Output-Pfad)

`nano skripte/logwatch/log-daily.sh`

**Mache notwendige Änderungen an `log-weekly.sh`**
(Output-Pfad)

`nano skripte/logwatch/log-weekly.sh`

**Voraussetzung:** Linger für den User (einmalig, Units laufen auch ohne Login): `loginctl enable-linger stef`

**Kopiere den Systemd-Service und -Timer (user-level)**

```
cp skripte/logwatch/logwatch-weekly.service ~/.config/systemd/user/
cp skripte/logwatch/logwatch-weekly.timer ~/.config/systemd/user/
```

**Aktiviere den Timer**

```
systemctl --user daemon-reload
systemctl --user enable --now logwatch-weekly.timer
```

Zeitplan: `logwatch-weekly` montags 09:30. Der tägliche Lauf von `log-daily.sh` ist kein eigener Timer mehr: Er wird als `ExecStartPre` von `auto-ai-log-triage.service` (automation-core, täglich 07:15) aufgerufen.
### db-dump

`db-dump.sh` sichert täglich alle laufenden Datenbank-Container. Die Container werden **automatisch am Image-Namen erkannt** (`mariadb`/`mysql`, `postgres`/`postgis`, `mongo`) – neue Datenbank-Container werden ohne Anpassung mitgesichert. Dumps: `mariadb-dump --all-databases --single-transaction`, `pg_dumpall` bzw. `mongodump --archive`, gzip-komprimiert nach `~/db-backups/<container>/<container>-YYYY-MM-DD.*.gz` (Rechte 600).

- **Zugangsdaten** werden ausschließlich im Container gelesen (Env, `*_FILE`, `FILE__*`, Socket-Auth, `/run/secrets/*root*`) und verlassen ihn nicht.
- **Prüfung:** Exit-Code, `gzip -t` und Abschlussmarke; unvollständige Dumps werden verworfen.
- **Fehler** bei einem Container werden als `err` ins Journal geloggt (logwatch findet sie), die übrigen Container laufen trotzdem durch. Exit-Code ≠ 0, sobald ein Dump fehlschlägt.
- **Aufbewahrung:** 14 Tage (`RETENTION_DAYS`), aufgeräumt wird nur nach erfolgreichem Dump.

#### Installation

`git clone https://github.com/steff-sson/helper.git && cd helper`

**Kopiere den Systemd-Service und -Timer (user-level)** (Pfad in `db-dump.service` ggf. anpassen; User braucht Docker-Rechte)

```
cp skripte/db-dump/db-dump.service ~/.config/systemd/user/
cp skripte/db-dump/db-dump.timer ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now db-dump.timer
```

Zeitplan: täglich 02:30 (vor btrbk), `Persistent=true`. Voraussetzung: Linger (siehe log-daily).

### paperless-backup
Täglicher Export der Paperless-Dokumente (`document_exporter --delete`, 06:30) und der Paperless-DB-Daten (`--data-only`, 06:40) über `docker compose` im Verzeichnis `~/docker`. Als User-Units (kein `User=`/`Group=`, kein `Requires=docker.service`), User braucht Docker-Rechte.

#### Installation

```
cp skripte/paperless-backup/paperless-backup*.service skripte/paperless-backup/paperless-backup*.timer ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now paperless-backup.timer paperless-backup-db.timer
```

Zeitplan: `paperless-backup` täglich 06:30, `paperless-backup-db` täglich 06:40, `Persistent=true`. Voraussetzung: Linger (siehe log-daily).

### duplicati
`restart-duplicati` startet den Duplicati-Container wöchentlich neu (Dienstag 09:00).

#### Installation

```
cp skripte/duplicati/restart-duplicati.service skripte/duplicati/restart-duplicati.timer ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now restart-duplicati.timer
```

Zeitplan: Dienstag 09:00, `Persistent=true`. Voraussetzung: Linger (siehe log-daily).

### ssd-messung
`skripte/ssd-messung/ssd-messung.py` sichert alle 10 Minuten die Schreibzähler der NVMe (SMART, Kernel, je Dienst und Container) nach `~/.local/state/ssd-messung/messung.jsonl`. Braucht kein Root. Neustarts von Server und Containern rechnet die Auswertung heraus; verloren geht dabei höchstens der Abschnitt seit der letzten Messung.

Auswerten: `skripte/ssd-messung/ssd-messung.py auswerten`

#### Installation

```
cp skripte/ssd-messung/ssd-messung.service skripte/ssd-messung/ssd-messung.timer ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now ssd-messung.timer
```

Abschalten: `systemctl --user disable --now ssd-messung.timer`

Voraussetzung: Linger (siehe log-daily).

### languagetool
`restart-languagetool` startet den LanguageTool-Container täglich um 03:00 neu (`docker compose restart languagetool` in `~/docker`).

#### Installation

```
cp skripte/languagetool/restart-languagetool.service skripte/languagetool/restart-languagetool.timer ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now restart-languagetool.timer
```

Voraussetzung: Linger (siehe log-daily).

### webhook
GitHub-Webhook-Server (`adnanh/webhook`, Port 9002) für den Blog-Build. Hooks: `~/docker/admin/webhook/blog/hooks.json`.

#### Installation

```
cp skripte/webhook/webhook.service ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now webhook.service
```

Voraussetzung: Linger (siehe log-daily).
