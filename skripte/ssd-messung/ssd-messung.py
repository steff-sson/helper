#!/usr/bin/env python3
"""SSD-Schreiblast ohne Root messen.

messen      haengt die aktuellen Zaehlerstaende als JSON-Zeile an das Log an (Timer)
auswerten   rechnet Differenzen aus; Neustarts von Server und Containern sind beruecksichtigt
"""
import collections
import datetime
import json
import os
import re
import subprocess
import sys
import time

GERAET = "nvme0n1"
LAUFWERK = "WD_Blue_SN570_500GB_221020450504"
LOG = os.path.expanduser("~/.local/state/ssd-messung/messung.jsonl")
CGROUP = "/sys/fs/cgroup"


def lies(pfad):
    with open(pfad) as f:
        return f.read()


def ausgabe(*befehl):
    try:
        return subprocess.run(befehl, capture_output=True, text=True, timeout=30, check=True).stdout
    except (OSError, subprocess.SubprocessError) as e:
        print(f"{befehl[0]}: {e}", file=sys.stderr)
        return ""


def smart():
    text = ausgabe("busctl", "--system", "call", "org.freedesktop.UDisks2",
                   f"/org/freedesktop/UDisks2/drives/{LAUFWERK}",
                   "org.freedesktop.UDisks2.NVMe.Controller", "SmartGetAttributes", "a{sv}", "0")
    m = re.search(r'"total_data_written" t (\d+)', text)
    return int(m[1]) if m else None


def cgroups():
    """Geschriebene Bytes je Slice (Ebene 1) und je Dienst/Container in system.slice."""
    nr = lies(f"/sys/block/{GERAET}/dev").strip()
    werte = {}
    for basis in ("", "system.slice/"):
        for e in os.scandir(f"{CGROUP}/{basis}"):
            if not e.is_dir():
                continue
            try:
                text = lies(f"{e.path}/io.stat")
            except OSError:
                continue
            m = re.search(rf"^{nr} .*?wbytes=(\d+)", text, re.M)
            if m:
                name = re.sub(r"^docker-([0-9a-f]{12})[0-9a-f]*\.scope$", r"docker:\1", e.name)
                werte[basis + name] = int(m[1])
    return werte


def messen():
    namen = dict(z.split() for z in ausgabe("docker", "ps", "--format", "{{.ID}} {{.Names}}").splitlines())
    zeile = {
        "t": int(time.time()),
        "boot": lies("/proc/sys/kernel/random/boot_id").strip(),
        "smart": smart(),
        "disk": int(lies(f"/sys/block/{GERAET}/stat").split()[6]) * 512,
        "cg": cgroups(),
        "namen": namen,
    }
    os.makedirs(os.path.dirname(LOG), exist_ok=True)
    with open(LOG, "a") as f:
        f.write(json.dumps(zeile, separators=(",", ":")) + "\n")


def differenz(alt, neu, neustart):
    return neu if neustart or alt is None or neu < alt else neu - alt


def auswerten(pfad):
    zeilen = []
    with open(pfad) as f:
        for z in f:
            try:
                zeilen.append(json.loads(z))
            except ValueError:
                print("Unlesbare Zeile uebersprungen", file=sys.stderr)
    if len(zeilen) < 2:
        sys.exit("Noch zu wenige Messungen")
    namen, tage, gesamt, fenster = {}, collections.Counter(), collections.Counter(), []
    dauer, neustarts, luecken, disk = collections.Counter(), 0, 0, 0
    for a, b in zip(zeilen, zeilen[1:]):
        namen.update(a["namen"])
        namen.update(b["namen"])
        neu = a["boot"] != b["boot"]
        neustarts += neu
        luecken += b["t"] - a["t"] > 1500
        d = differenz(a["disk"], b["disk"], neu)
        teile = collections.Counter()
        for k, v in b["cg"].items():
            teile[k] = differenz(a["cg"].get(k), v, neu)
        slices = sum(v for k, v in teile.items() if "/" not in k)
        dienste = sum(v for k, v in teile.items() if k.startswith("system.slice/"))
        einzeln = collections.Counter()
        for k, v in teile.items():
            if k == "system.slice":
                continue
            k = k.removeprefix("system.slice/")
            if k.startswith("docker:"):
                k = namen.get(k[7:], k)
            einzeln[k] += v
        einzeln["(beendete Dienste)"] = max(0, teile["system.slice"] - dienste)
        einzeln["(nicht zugeordnet, v. a. btrfs)"] = max(0, d - slices)
        gesamt.update(einzeln)
        tag = datetime.datetime.fromtimestamp(b["t"]).strftime("%a %d.%m.")
        tage[tag] += d
        dauer[tag] += b["t"] - a["t"]
        disk += d
        fenster.append((d, b["t"], b["t"] - a["t"], einzeln.most_common(2)))
    s = zeilen[-1]["t"] - zeilen[0]["t"]
    zeit = lambda t: datetime.datetime.fromtimestamp(t).strftime("%d.%m. %H:%M")
    print(f"Zeitraum {zeit(zeilen[0]['t'])} bis {zeit(zeilen[-1]['t'])} ({s / 3600:.1f} h), "
          f"{len(zeilen)} Messungen, Neustarts {neustarts}, Luecken {luecken}")
    sm = [z["smart"] for z in zeilen if z["smart"]]
    if len(sm) > 1:
        print(f"SMART-Zaehler:  {(sm[-1] - sm[0]) / 1e9:8.1f} GB = {(sm[-1] - sm[0]) / s * 86400 / 1e9:.1f} GB/Tag")
    print(f"Kernel-Zaehler: {disk / 1e9:8.1f} GB = {disk / s * 86400 / 1e9:.1f} GB/Tag")
    print("\nJe Tag (GB, erfasste Stunden)")
    for k, v in tage.items():
        print(f"  {k} {v / 1e9:8.1f}  {dauer[k] / 3600:5.1f} h")
    print("\nVerursacher (GB, GB/Tag)")
    for k, v in gesamt.most_common(15):
        print(f"  {v / 1e9:8.2f} {v / s * 86400 / 1e9:8.2f}  {k}")
    print("\nStaerkste Abschnitte")
    for d, t, sek, top in sorted(fenster, key=lambda x: x[:2], reverse=True)[:10]:
        print(f"  bis {zeit(t)} {d / 1e9:7.2f} GB in {sek / 60:.0f} min: "
              + ", ".join(f"{k} {v / 1e9:.2f}" for k, v in top))


if __name__ == "__main__":
    if sys.argv[1:2] == ["messen"]:
        messen()
    elif sys.argv[1:2] == ["auswerten"]:
        auswerten(sys.argv[2] if len(sys.argv) > 2 else LOG)
    else:
        sys.exit("Aufruf: ssd-messung.py messen | auswerten [Logdatei]")
