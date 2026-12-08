# Plan: Computer Use mit Bot Desktop in der Hermes-VM (opt-in)

Datum: 2026-12-03
Bezug: `tasks/setup-hermes.sh`, `templates/hermes/provision-guest.sh`,
`docs/plans/hermes-vm-refactor.md`, `docs/research/hermes-agent-vm-install.md`

## Ausgangslage

Hermes Agent hat das Toolset `computer_use`. Das Toolset steuert Fenster über das Programm
`cua-driver` aus dem Repo `trycua/cua`. Auf einem Linux-Gast ohne Bildschirm braucht
`computer_use` einen eigenen Desktop. Hermes liefert dafür den Bot Desktop: TigerVNC `Xvnc`
und ein minimales Xfce je Profil, erreichbar über einen privaten RFB-Socket. Hermes Desktop
zeigt diesen Desktop unter Bots → Bot → Screen. Der Weg dorthin läuft über `hermes serve`.

Die gepinnte Hermes-Version ist Tag `v2026.9.24`, Commit `f97608f1…` (Eintrag `hermes` in
`versions.yml`). Belege in diesem Plan beziehen sich auf diesen Commit.

Probleme im aktuellen Stand:

- Der Hermes-Installer bekommt kein `--skip-computer-use`. Er installiert darum `cua-driver`
  von `trycua/cua` `main` in der neuesten Version. Diese Version ist nicht gepinnt.
- Der Installer läuft nur, wenn sich der Hermes-Commit ändert. Ein Schritt, der vom Installer
  abhängt, konvergiert bei einem Re-Run nicht.
- Es gibt keine Bot-Desktop-Pakete, keine Konfiguration und keine Prüfung.

## Ziel und Anforderungen

Muss:

- Die neue Variable `HERMES_COMPUTER_USE` schaltet die Funktion ein. Der Standard ist `false`.
- Jeder Lauf mit `HERMES_COMPUTER_USE=true` konvergiert Pakete, `cua-driver`, Konfiguration
  und Browser. Danach prüft der Lauf das Ergebnis. Ein Fehler endet mit Exit-Code ungleich 0.
- Die Version von `cua-driver` steht in `versions.yml`. Kein Skript enthält die Version.
- Der Hermes-Installer bekommt immer `--skip-computer-use`.
- Mit `HERMES_COMPUTER_USE=false` entfernt das Skript nichts.
- `setup-hermes.sh --help` funktioniert ohne PyYAML.

Kann:

- Eine neue VM mit Computer Use bekommt mehr RAM und mehr vCPUs.

## Lösung

Überblick: `setup-hermes.sh` liest die Pins von `cua-driver` und gibt sie an
`provision-guest.sh` weiter. `provision-guest.sh` bekommt einen neuen Schritt
„Computer Use“. Der Schritt läuft nach der Modell-Konfiguration und vor dem Neustart des
Gateways. Er setzt `cua_changed=true`, wenn er etwas ändert. Dann startet das Skript
`hermes-gateway.service` und `hermes-serve.service` neu.

Es gibt keine neue Template-Datei. Die Kopierliste in `setup-hermes.sh` und der Wheel-Payload
bleiben darum gleich. Der Payload enthält `templates/` vollständig (`force-include` in
`pyproject.toml`).

### Version von cua-driver

Entscheidung: `cua-driver-rs-v0.28.2`, Tag-Commit `fc188250b4ca8549b8e61f937fdb1fb560770e86`.

Hermes selbst pinnt keine Version. Hermes fordert nur 0.20.0 oder höher und sagt im Code:
Es gibt keinen Schalter für einen Pin (`cua_backend_driver.py:19-20`).

Beleg für die Wahl:

- Der Hermes-Commit ist vom 2026-09-24, 10:08 UTC. Das neueste Release von `cua-driver-rs`
  war zu diesem Zeitpunkt 0.28.2 (2026-09-15). Release 0.28.3 kam am 2026-09-24 um 20:48 UTC.
- Hermes nennt 0.28.2 als gemessene und getestete Version:
  `hermes_cli/config_defaults.py:2505`, `tools/computer_use/cua_backend.py:87`,
  `tests/tools/test_computer_use_doctor_stale_units.py:27`,
  `tests/hermes_cli/test_computer_use_cli.py:178`.
- Das Release hat die Archive `cua-driver-rs-0.28.2-linux-arm64-binary.tar.gz` und
  `…-linux-x86_64-binary.tar.gz`. Der Zielserver ist aarch64.

Beleg für die Kompatibilität: Hermes verlangt Version 0.20.0 oder höher und ein Manifest mit
bestimmten Argumenten. Die Forderung steht in `tools/computer_use/cua_backend_driver.py:24-29`.
Die Prüfung steht in `_manifest_contract_reason`, Zeile 154-174. Das Manifest von 0.28.2
(`libs/cua-driver/rust/crates/cua-driver/src/cli.rs:1812-1850` im Tag-Commit) erfüllt alle
Forderungen:

| Unterbefehl | Hermes fordert | 0.28.2 liefert |
|---|---|---|
| `mcp_invocation` | `args` als Liste | `{"command": …, "args": ["mcp"]}` |
| `mcp` | `--socket`, `--grant` | beide |
| `serve` | `--socket`, `--permission-mode`, `--capability-manifest`, `--approve-capability-manifest`, `--embedded` | alle fünf |
| `stop` | `--socket` | ja |

Eintrag in `versions.yml`: `datasource: github-tags`, `version` ist der Tag, `digest` ist der
Tag-Commit, `versioning` ist ein Regex auf `cua-driver-rs-vX.Y.Z`. Der Grund für
`github-tags`: `trycua/cua` markiert jedes Release von `cua-driver-rs` als Prerelease.
Renovate ignoriert diese Releases bei `github-releases`. Der Eintrag `llama-cpp` beschreibt
dieselbe Falle.
Nightly-Tags passen nicht auf den Regex.

Kopplung an `hermes`: Eine neue Hermes-Version kann eine andere Treiber-Version erwarten. Darum
verlangt `renovate.json` für `cua-driver` eine Freigabe im Dependency Dashboard. Eine Gruppe mit
`hermes` hilft nicht, denn die Gruppe schlägt trotzdem den neuesten Treiber vor. Die Kommentare
an beiden Einträgen in `versions.yml` sagen: `cua-driver` zusammen mit `hermes` anheben.

### Installation von cua-driver

Kette in Release 0.28.2:

- `install.sh` ist nur ein Wrapper. Ohne Nachbardatei lädt er `_install-rust.sh` von
  `https://cua.ai/driver/_install-rust.sh`. Diese Quelle ist nicht gepinnt.
- `_install-rust.sh` lädt `_install-common.sh` von `cua.ai`, wenn die Datei nicht daneben
  liegt. Auch diese Quelle ist nicht gepinnt. Das Skript führt den Inhalt mit `source` aus.
- `_install-rust.sh` beachtet `CUA_DRIVER_RS_VERSION` und lädt dann genau dieses Release.

Lösung: `provision-guest.sh` lädt `_install-rust.sh` und `_install-common.sh` aus
`https://raw.githubusercontent.com/trycua/cua/<Tag-Commit>/libs/cua-driver/scripts/` in ein
temporäres Verzeichnis. Der Commit im Pfad pinnt den Inhalt. Das Skript schreibt die SHA-256
beider Dateien ins Log, wie `fetch_and_run` in `lib/helpers.sh`. `fetch_and_run` selbst passt
nicht: `lib/helpers.sh` liegt nicht im Gast, und der Installer braucht zwei Dateien
nebeneinander. Danach startet das Skript `_install-rust.sh` mit diesen Variablen:

- `CUA_DRIVER_RS_VERSION` setzt die gepinnte Version.
- `CUA_DRIVER_RS_NO_MODIFY_PATH=1` verhindert eine Änderung an `~/.bashrc`.
- `CUA_DRIVER_RS_TELEMETRY_ENABLED=0` stoppt das Install-Event. Der Standard von `cua-driver`
  sendet dieses Event. Hermes schaltet die Telemetrie ab (`computer_use.cua_telemetry: false`).

Der Schritt läuft nur, wenn `cua-driver --version` eine andere Version meldet. Danach prüft das
Skript die Version und den Vertrag mit `hermes computer-use status`. Dieser Befehl benutzt
dieselbe Vertragsprüfung wie die automatische Reparatur in Hermes.

Befund: `_install-rust.sh` lädt am Ende `https://cua.ai/driver/post-install-hints.txt`. Das
Skript zeigt diesen Text nur an und führt ihn nicht aus.

Befund, nicht behebbar: Der Installer 0.28.2 prüft das Archiv nicht gegen `checksums.txt`.
Die Flags `--require-signature`, `CUA_DRIVER_NO_CONNECT` und `CUA_DRIVER_NO_TEST` gibt es in
0.28.2 nicht. Die Integrität des Archivs hängt nur an TLS und an GitHub.

### Hält der Pin?

| Pfad | Verhalten am gepinnten Commit | Maßnahme |
|---|---|---|
| `hermes update` | `_refresh_cua_driver_after_update` installiert das neueste Release, wenn `updates.refresh_cua_driver` wahr ist (Standard). | Das Skript setzt `updates.refresh_cua_driver: false`. |
| Laufzeit von `computer_use` | `_maybe_repair_runtime_contract` installiert von `main`, nur wenn der Vertrag nicht erfüllt ist. | 0.28.2 erfüllt den Vertrag. Das Skript prüft den Vertrag. |
| `hermes tools`, `hermes computer-use install` | Ohne Binary installieren beide von `main`. Mit kompatiblem Binary laden beide nichts. | Das Skript installiert den Treiber vor jeder Änderung am Toolset. |
| `hermes computer-use install --upgrade`, `cua-driver update --apply` | Beide installieren das neueste Release. | Nur manuell. Der nächste Lauf von `setup-hermes.sh` setzt den Pin wieder. |
| Kanal `~/.cua-driver/release-channel` | Der Installer ignoriert den Kanal, wenn `CUA_DRIVER_RS_VERSION` gesetzt ist. | Keine. |
| `cua-driver` selbst | Der Treiber zeigt nur einen Hinweis auf neue Versionen. Er installiert nichts selbst. | Keine. |

### Bot Desktop

Pakete: die Liste `PACKAGES["apt"]` aus `tools/bot_desktop/runtime.py` plus `at-spi2-core`.
Das Skript installiert nur fehlende Pakete und benutzt `--no-install-recommends` wie Hermes.
Der Grund: Die Empfehlungen ziehen Bildschirmschoner, Power-Manager und Polkit-Agent nach.
Diese Programme will `launcher.sh` gerade nicht haben.

Grund für `at-spi2-core`: `cua-driver` liest Fenster über AT-SPI. AT-SPI braucht den Dienst
`org.a11y.Bus` auf dem Session-Bus. Beleg: `LINUX.md` im Skill-Pack von `cua-driver`. Das Paket
liefert `at-spi-bus-launcher` und die Aktivierung über D-Bus.

Browser: `launcher.sh` legt im Dock einen Browser an, wenn `tools/bot_desktop/browser.py`
ein Chromium findet. Den Playwright-Chromium installiert der Hermes-Installer nur als
„best effort“ und nur bei einem Lauf des Installers. Darum prüft das Skript das Feld `browser`
in `hermes computer-use screen status --json`. Wenn das Feld leer ist, startet das Skript
`npx playwright install --with-deps chromium` im Checkout von Hermes. Danach muss das Feld
gefüllt sein. Das Snap-Paket `chromium` ist kein Ersatz, denn der Hermes-Installer entfernt
diesen Weg absichtlich.

Konfiguration: Das Skript liest jeden Schlüssel mit `hermes config get --json`. Es schreibt
nur bei einer Abweichung.

- `bot_desktop.auto_start: true`. Der Desktop startet dann beim ersten Gebrauch von
  `computer_use` (`ensure_started_for_tool` in `tools/bot_desktop/runtime.py`).
- `updates.refresh_cua_driver: false` (siehe Tabelle oben).
- Toolset `computer_use` auf der Plattform `cli`. Hermes Desktop benutzt über `hermes serve`
  dieselbe Liste (`tui_gateway/server.py`, `_load_enabled_toolsets`). Mechanismus:
  `hermes tools enable computer_use --platform cli` (`hermes_cli/subcommands/tools.py`,
  `tools_disable_enable_command` in `hermes_cli/tools_config_mcp.py`). Das Toolset ist im
  Standard von `hermes-cli` schon aktiv (`toolsets.py`, `_HERMES_CORE_TOOLS`). Das Skript ruft
  `enable` darum nur auf, wenn `hermes tools list --platform cli` das Toolset als
  deaktiviert zeigt. Der Grund: `enable` speichert eine explizite Liste statt des Standards.
- Andere Plattformen (Telegram, Discord und weitere) ändert das Skript nicht.

Prüfung nach jedem Lauf:

1. `hermes computer-use screen status --json` muss `installed: true` melden.
2. Wenn der Desktop nicht läuft, startet das Skript ihn mit
   `hermes computer-use screen start`. Hermes begrenzt den Start auf 15 Sekunden.
3. `screen status --json` muss `running: true` melden.
4. Das Skript startet `hermes computer-use doctor --json`. Exit-Code 2 ist ein Fehler. Wenn
   die Prüfung `screen_capture_capability` den Wert `fail` meldet, ist das ein Fehler.
5. Wenn `ax_capability` nicht `pass` meldet, schreibt das Skript eine Warnung. Wenn
   `screen_capture_capability` fehlt, schreibt das Skript auch eine Warnung. Der Grund: Der
   Ersatzbericht von Hermes für alte Treiber hat diese Zeile nicht.
6. Wenn das Skript den Desktop in Schritt 2 gestartet hat, stoppt es ihn wieder. Das gilt
   auch für den Fehlerpfad.

Grund für Schritt 5: `cua-driver` prüft mit `NameHasOwner("org.a11y.Bus")`. Dieser Aufruf
startet den Dienst nicht über D-Bus. `launcher.sh` setzt `NO_AT_BRIDGE=1` und maskiert den
Autostart `at-spi-dbus-bus`. Darum ist ein Fehlschlag hier eine Warnung und ein Testpunkt.

Erwartung aus dem Quelltext, nicht im Betrieb geprüft: Beim Start liest `cua-driver` die
Eigenschaften von `org.a11y.Status` auf `org.a11y.Bus`. Die Stelle ist
`configure_linux_runtime` in `cua-driver-sdk/src/runtime.rs:657-666` und `a11y.rs`. Dieser
Aufruf kann den Dienst über D-Bus aktivieren, wenn `at-spi2-core` installiert ist. Der Aufruf
fehlt nur bei `NO_AT_BRIDGE=1`. Hermes gibt diese Variable nicht an `cua-driver` weiter.

### Größe der VM

Wenn `HERMES_COMPUTER_USE=true` ist und `HERMES_VM_RAM` oder `HERMES_VM_VCPU` fehlt, erstellt
das Skript eine neue VM mit 8 GiB RAM und 4 vCPUs. Hermes startet den Desktop nur mit
mindestens 1536 MB freiem Speicher (`bot_desktop.min_free_memory_mb`). Xfce mit einem
Chromium braucht laut Hermes mehr als 1 GB. Eine bestehende VM bleibt unverändert. Wenn sie
kleiner ist, schreibt das Skript eine Warnung mit den `virsh`-Befehlen zum Vergrößern.

### Netzwerk und Egress-Filter

Bot Desktop und `cua-driver` brauchen keine neue Regel im nwfilter. Beleg:

- `Xvnc` startet mit `-rfbport -1`, `-nolisten tcp` und einem Unix-Socket mit Modus 0600
  (`tools/bot_desktop/launcher.sh:260-263`).
- Hermes Desktop erreicht den Socket über `hermes serve` (`hermes_cli/web_routers/display.py`).
  Dieser Weg benutzt den bestehenden Port von `HERMES_SERVE`.
- Downloads gehen zu `github.com` und `raw.githubusercontent.com`. Das ist Internet, und der
  Filter erlaubt Internet.

### Abgeschaltet

Mit `HERMES_COMPUTER_USE=false` entfernt das Skript keine Pakete, keinen Treiber und keine
Konfiguration. Hinweis: Hermes bietet `computer_use` an, solange ein `cua-driver` existiert.
Auf einer bestehenden VM bleibt darum ein früher installierter, ungepinnter Treiber aktiv.
Das Skript schreibt in diesem Fall einen Hinweis ins Log.

## Alternativen

| Option | Vorteil | Nachteil | Entscheid |
|---|---|---|---|
| Pakete über `hermes computer-use screen install --yes` | Liste folgt Hermes | Kein `apt-get update`, alles oder nichts, ohne `at-spi2-core` | Nein |
| Neuestes stabiles Release von `cua-driver` pinnen | Neueste Fehlerkorrekturen | Hermes am Pin ist nicht damit getestet | Nein |
| Archiv selbst laden und gegen `checksums.txt` prüfen | Prüfsumme im Log | Doppelter Download, Nachbau des Installers | Nein |
| `doctor` mit `overall: ok` als harte Prüfung | Einfach | Schlägt auch bei korrektem Aufbau fehl, wenn AT-SPI noch nicht läuft | Nein |

## Risiken

VORSICHT: `hermes computer-use install --upgrade` nicht benutzen. Der Befehl installiert das
neueste Release von `main` und bricht den Pin bis zum nächsten Lauf von `setup-hermes.sh`.

VORSICHT: Ein Neustart des Gateways beendet einen Bot Desktop, den das Gateway gestartet hat.
Das Skript startet das Gateway nur bei einer Änderung neu.

## Umsetzungsschritte

1. Den Eintrag `cua-driver` in `versions.yml` und die Regel in `renovate.json` anlegen.
2. In `setup-hermes.sh` die Variable `HERMES_COMPUTER_USE` und die Pins ergänzen.
3. In `setup-hermes.sh` die Pins erst nach dem Parsen der Argumente lesen. Ergebnis: `--help`
   läuft ohne PyYAML.
4. In `setup-hermes.sh` die Größe der VM und die Warnung für bestehende VMs ergänzen.
5. In `provision-guest.sh` den Installer mit `--skip-computer-use` aufrufen.
6. In `provision-guest.sh` den Schritt „Computer Use“ ergänzen.
7. `AUTOMATIONS.md`, `machine-config.yml.example` und `tests/machine-config.test.yml` ändern.
8. `shellcheck`, `yamllint`, `bash -n`, `tests/lint.sh` und `tests/unit` laufen lassen.

## Tests auf dem Zielserver

Die VM-Tests aus `tests/README.md` liefen nicht. Der Grund: Kein KVM-Host war verfügbar.
Ein Operator muss diese Fälle auf dem Zielserver prüfen:

1. Neue VM mit `HERMES_COMPUTER_USE=true`. Ergebnis: Die VM hat 8 GiB und 4 vCPUs.
   `cua-driver --version` meldet `0.28.2`. Der Lauf endet mit Exit-Code 0.
2. Zweiter Lauf ohne Änderung und ohne `HERMES_LLM_BASE_URL`. Ergebnis: Kein Paket, kein
   Treiber und kein Schlüssel ändert sich. Das Gateway startet nicht neu. Mit
   `HERMES_LLM_BASE_URL` startet das Gateway bei jedem Lauf neu. Das war schon vorher so.
3. Bestehende VM ohne Computer Use, dann `HERMES_COMPUTER_USE=true`. Ergebnis: Die Warnung zur
   Größe erscheint, wenn die VM kleiner als 8 GiB oder 4 vCPUs ist. Der Lauf endet mit
   Exit-Code 0.
4. `HERMES_COMPUTER_USE=false` auf einer VM mit Computer Use. Ergebnis: Das Skript entfernt
   nichts. Das Log nennt den vorhandenen Treiber.
5. In Hermes Desktop unter Bots → Bot → Screen eine Aufgabe mit `computer_use` starten.
   Ergebnis: Der Desktop startet, und der Agent öffnet und bedient den Browser.
6. Das Ergebnis von `ax_capability` in `hermes computer-use doctor` lesen, während der Desktop
   läuft.

## Offene Punkte

- AT-SPI ist nicht belegt. Testpunkt 6 klärt, ob `org.a11y.Bus` im Bot Desktop einen Besitzer
  bekommt. Wenn nicht, braucht der Desktop einen Start von `at-spi-bus-launcher`. Diese
  Änderung gehört zu Hermes, nicht zu diesem Repo.
- Der Installer 0.28.2 prüft keine Prüfsumme des Archivs. Eine neuere Version von
  `cua-driver` kann das beheben. Die Wahl dieser Version hängt am nächsten Pin von `hermes`.
- Das Gast-Image von virt-runner bestimmt die Ubuntu-Version. Hypothese, nicht geprüft:
  Playwright kennt diese Version. Wenn nicht, schlägt der Fallback für den Browser fehl.
