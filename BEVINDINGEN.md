# Bevindingen — avalon-xtx-rdna3

> Werkdocument voor het onderzoek in dit codebase. Laatste update: 2026-12-07.
> Dit bestand bijhouden naarmate het onderzoek verder gaat; de codebase zelf is **niet** gewijzigd.

## 1. Wat is dit project?

Een installatie- en beheer-overlay ("harness") in Bash/Python die in één schone Ubuntu/Debian
LXC-container op Proxmox VE het volgende installeert en draaiend houdt:

- **Avalon** — een snelle llama.cpp-fork (`github.com/freriadoc/Avalon`, ref `qwen4-fixes-2026-12-05`)
- **Qwen4-35B-A3B** — model in Avalon-quantisatie IQ4_K (3 delen, ~39 GiB) + MTP-head Q8_0 (ggml-org) + optioneel mmproj-F16 (unsloth, vision)
- **ROCm 10.2.0** — als AMD-tarball (geen apt-repo), uitgepakt in `/opt/rocm-10.2`, target `gfx1100`
- **Hardware**: AMD RX 7900 XTX (24 GB VRAM), doorgegeven aan de LXC via `/dev/kfd` + `/dev/dri/renderD128`

De overlay zelf staat op `github.com/proaiopt/avalon-xtx-rdna3` en wordt op de doelmachine
gecloned naar `/opt/ai/avalon-xtx-rdna3`. Deze lokale map is een zip-download (`-main`),
**geen git-repo** (geen `.git`), en ligt op Windows — de scripts zijn alleen voor de doelmachine (bash, systemd, apt).

Ontwerpgedachte: via `variant.env` herbruikbaar voor **varianten** (strata-xtx-familie) die
naast elkaar in één container kunnen bestaan, maar nooit tegelijk (dezelfde GPU en poort 8080).

## 2. Structuur (18 bestanden, geen README/LICENSE/tests)

```
install.sh                 # entrypoint in de container (curl | bash); clone repo + start avx-auto.sh als systemd-unit 'avx-install'
variant.env                # identiteit van deze variant: AVX_NAME, CMD_PREFIX, upstream-defaults, CONFLICTS-lijst
avx.conf.example           # voorbeeldconfig; wordt gekopieerd naar /etc/avalon-xtx-rdna3/avx.conf (shell-syntax, gesourct)
bin/
  avx-lib.sh               # gedeelde lib: laadt variant.env + avx.conf, paden, helpers (say/ok/warn/die, wait_loaded, smoke_test, rocm_install, build_server, model_download)
  avx-auto.sh              # dunne wrapper: chmod +x, dan avx-bootstrap.sh; "AUTO KLAAR" bij succes
  avx-bootstrap.sh         # eerste installatie, 6 stappen, idempotent (zie §3)
  avx-check.sh             # read-only preflight: GPU-toegang, RAM, memlock, swap, schijf, toolchain
  avx-tools.sh             # apt-toolchain (git, build-essential, cmake, ninja, python3, …), optioneel git-PPA, locale
  avx-serve.sh             # exec llama-server met args uit avx.conf (draait onder systemd)
  avx-status.sh            # kort overzicht: versie, service, laatste update, health
  avx-update.sh            # upstream bijwerken + bouwen + rooktest + automatische rollback (zie §4)
  avx-verify.py            # SHA-256-controle van HF LFS-bestanden tegen de HF-API; kapotte bestanden verwijderen
host/
  install-ct.sh            # volledig automatisch, gestart op de PROXMOX-HOST: memlock-regel, CT opstarten, overlay+installatie starten
  set-memlock.sh           # eenmalig: 'lxc.prlimit.memlock: unlimited' bovenaan /etc/pve/lxc/<CTID>.conf
  proxmox-lxc.conf         # referentieregels voor de LXC-config: 16 cores, 80 GiB RAM, swap 0, dev0/dev1 GPU gid=44, memlock unlimited
systemd/
  avalon-xtx.service       # templateservice (bootstrap patcht User/Group/WorkingDirectory/ExecStart/AVX_CONF via sed)
  avalon-xtx-update.service# oneshot: avx-update.sh --auto, TimeoutStartSec=3h
  avalon-xtx-update.timer  # wekelijks zo 04:30 (+30 min random), Persistent; standaard UIT (wordt niet ge-enable'd)
```

## 3. Installatieflow (avx-bootstrap.sh, 6 stappen)

1. **Toolchain** (`avx-tools.sh`)
2. **Gebruiker + mappen**: gebruiker `avalon` (groepen render/video), `/etc/avalon-xtx-rdna3`,
   `/var/log/avalon-xtx-rdna3`, `/var/lib/avalon-xtx-rdna3`, DATA_DIR eigendom; kernel mem-tuning
   via `/etc/sysctl.d/99-avalon-mem.conf` (faalt stil in LXC, "Avalon werkt ook zonder")
3. **ROCm 10.2**: tarball downloaden → `$ROCM_DIR.part` → atomische `mv`; `rocminfo`-controle op gfx1100
4. **Avalon**: clone naar `/opt/ai/avalon`, checkout op `UPSTREAM_REF` (detach), bouwen voor gfx1100
   met amdclang uit de ROCm-tarball (alleen target `llama-server`; 10–30 min);
   overslaan als `built-commit` == target
5. **Model**: `hf download` (uit `.venv` in de Avalon-map) + SHA-256-verificatie; hervatbaar
6. **Service**: systemd-units installeren (met sed-patches + `Conflicts=` van de CONFLICTS-lijst),
   andere varianten stoppen + uitschakelen, symlinks in `/usr/local/bin`
   (avx-auto, avx-bootstrap, avx-check, avx-status, avx-tools, avx-update — lib/serve uitgesloten),
   service starten, wachten op `/health`, rooktest ("Wat is de hoofdstad van Frankrijk?" → "Paris"),
   tag `avx-good-*` zetten

Bij falen: `trap` op EXIT start gestopte conflicterende variants weer op.
Idempotentie is een expliciet ontwerpdoel ("opnieuw draaien is veilig").
Als het script niet in `/opt/ai/avalon-xtx-rdna3` draait, kopieert het zichzelf (rsync) daarheen
en gaat verder vanaf die overlay.

## 4. Updateflow (avx-update.sh)

`--auto` (timer) | `--force` | `--ref <ref>` | `--no-tools` | `--rollback` | `--dry-run`

1. `flock` op `/run/avalon-xtx-rdna3-update.lock`; log via `tee` naar `/var/log/.../update-<ts>.log`
2. Toolchain updaten (tenzij `UPGRADE_OS_PACKAGES=no` of `--no-tools`)
3. Overlay zelf `git pull --ff-only`; bij gewijzigde HEAD **re-exec** naar het nieuwe script (AVX_REEXEC-waakhond)
4. `git fetch --tags --force`; target = `--ref` of `UPSTREAM_REF`; == `$STATE_DIR/good` → "niets nieuw", exit 0
5. Backup: HEAD-commit + `build/bin` → `/var/lib/avalon-xtx-rdna3/prev`
6. Service stoppen → checkout → bouwen. Mislukt → **rollback** (commit + binaries terug) → exit 4 (of 5 als rollback faalt)
7. Starten + `wait_loaded` + rooktest. Mislukt → rollback → exit 4/5
8. Succes: tag `avx-good-<datum>` (oude tags bijhouden tot `KEEP_GOOD_TAGS`=10), `$STATE_DIR/good` updaten,
   status-JSON naar `/var/lib/avalon-xtx-rdna3/last-update.json`

## 5. Server-args (avx-serve.sh → llama-server)

- `-m <IQ4K deel 1>` (3 delen, rest laadt automatisch), `-c 524288` (512k), `-b/-ub 32768`, `-fa on`
- KV-cache: `-ctk q8_0 -ctv q4_0`
- `--jinja --parallel 1`, host 0.0.0.0 poort 8080 (API_KEY optioneel)
- **MTP-speculative decoding**: `-md <mtp-Q8_0>` `--spec-type draft-mtp --spec-draft-n-max 2 -ubd 256 -ctkd q8_0 -ctvd q8_0`
- Vision (indien `VISION=yes`): `--mmproj --no-mmproj-offload` (encoder op CPU, VRAM blijft voor expert-cache)
- Env `GGML_CUDA_MOE_CACHE_MIN_EXPERT_KB=256` (zoals Avalon's eigen install.sh)
- `EXTRA_ARGS` wordt bewust zonder quotes doorgesplit (shellcheck-disable aanwezig)

## 6. Pad- en naamconventies

| Wat | Waarde |
|---|---|
| Service / config / log / state | `avalon-xtx-rdna3` (via `variant.env`) |
| Config | `/etc/avalon-xtx-rdna3/avx.conf` (+ optioneel `api-key` bestand) |
| Overlay | `/opt/ai/avalon-xtx-rdna3` |
| Avalon-clone + build | `/opt/ai/avalon` (+ `.venv`, `build/`, `build-*.log`) |
| Modellen | `/opt/ai/Avalon-data/Qwen4-35B-A3B-Avalon-GGUF` e.d. |
| ROCm | `/opt/rocm-10.2` |
| Logs | `/var/log/avalon-xtx-rdna3/{bootstrap,update}-*.log`, `/var/log/avx-install.log` |
| State | `/var/lib/avalon-xtx-rdna3/{good, built-commit, last-update.json, tools-updated, prev/, .avx-verified}` |
| Commando's | `/usr/local/bin/avx-{auto,bootstrap,check,status,tools,update}` |

Conflicterende variants (nooit tegelijk): `strata-xtx`, `strata-xtx-rocm714`, `strata-xtx-rocm10`, `strata-xtx-rdna3`, `strata-xtx-mainline`.

## 7. Stijl & patronen

- **Alle comments en messages in het Nederlands**, incl. foutmeldingen met directe herstelacties.
- Strikte scripts: alleen `set -u` (install.sh) + `set -o pipefail` (avx-lib); verder nadruk op idempotentie.
- Logging via `exec > >(tee -a ...)`; detachement via `systemd-run --unit=... --collect`.
- Systeem-wijzigingen altíid als `SERVICE_USER` waar het kan (`runuser`; `git_a` helper) — "geen root-bestanden in de clone".
- Systeemtemplates (systemd-units) bevatten deze variant's paden hardcoded; bootstrap patcht ze met `sed` naar de werkelijke waarden.
- `avx-lib.sh` heeft generieke fallbacks (`AVX_NAME=avalon-xtx`) die `variant.env` overschrijft → ontwerp voor meerdere varianten uit één scriptset.

## 8. Observaties / onvolkomenheden (genoteerd, NIET veranderd)

1. ~~VISION-commentaar klopt niet met waarde~~ — **Opgelost 2026-12-07 (door gebruiker):** de zin
   bedoelde "werkt het niet, zet dan VISION=no"; waarde `VISION=yes` is correct. De server laadt
   de mmproj met Qwen4 wél (geverifieerd in het log); alleen het sturen van een afbeelding is niet
   getest. Commentaar herschreven (`avx.conf.example:24-26`).
2. ~~memlock-veld komt niet overeen~~ — **Opgelost 2026-12-07 (door gebruiker):** `avx-check.sh:45-47`
   checkt nu zowel $4 (soft) als $5 (hard); de melding toont beide waarden (soft/hard).
   Lat nu gelijk aan `install.sh`. Details in §10.
3. ~~"Verandert niets"~~ — **Opgelost 2026-12-07 (door gebruiker):** `mkdir -p "$DATA_DIR"` verwijderd
   uit `avx-check.sh`; `findmnt` gebruikt nu de dichtstbijzijnde bestaande voorouder (regel 51, `dd`).
   Het restpunt (regel 54: `df` op `$DATA_DIR` i.p.v. `$dd`) is **ook opgelost** (gebruiker,
   2026-12-07): `df -Pk "$dd"`. Bestaat `$DATA_DIR` al, dan is `dd` gelijk aan `$DATA_DIR` →
   gedrag identiek aan vroeger; bestaat hij nog niet, dan geen df-fout/misleidend "0 GiB vrij" meer.
4. ~~JSON-escapen~~ — **Opgelost 2026-12-07 (door gebruiker):** `status()` in `avx-update.sh:30-31`
   verwijdert nu ook backslashes, newlines, CR en tabs (aanhalingstekens → single quotes);
   getest met lastige tekst → geldige JSON. Klein restpunt: andere besturingstekens (<0x20)
   worden niet gestript — in de praktijk irrelevant (detail-strings komen uit git log/vaste meldingen).
5. **Duplicaat in de lokale kopie (artifact, geen deel van het project):** `bin/avx-check-1.sh` is
   een byte-identieke kopie van `bin/avx-check.sh` (zelfde SHA-256 `4FFB9BD6…`; geschreven
   2026-12-07 02:19:13 resp. 02:19:52). Vermoedelijk Windows-kopieconflict ("-1"-suffix) bij het
   plaatsen van de fixes. Niets verwijst ernaar (bootstrap roept expliciet `avx-check.sh` aan),
   maar: de symlink-lus in `avx-bootstrap.sh` zou op de doelmachine een nutteloze
   `/usr/local/bin/avx-check-1` maken, en bij een push naar GitHub reist het duplicaat mee.
   → Advies: verwijderen. Nog niet gedaan (wacht op instructie).
5. **Timer wordt niet ge-enable'd** bij installatie — expliciet de bedoeling ("standaard UIT").
6. **Deze lokale kopie heeft geen `.git`** → de overlay-zelfupdate-stap van `avx-update.sh` werkt
   hier niet; dat kan alleen op de doelmachine in `/opt/ai/avalon-xtx-rdna3`.
7. **`wait_loaded`** geeft 2 terug bij service-failure en 1 bij timeout; aanroepers behandelen beide als fataal (`|| die`).
8. Geen CI, geen tests, geen shellcheck-pipeline; `avx-verify.py` gebruikt een mtime-gecacheerde
   verificatielijst (`.avx-verified`) — hertypen gebeurt alleen bij gewijzigd bestand/mtime.

## 9. Open questions (niet te beantwoorden vanaf deze machine)

- Hoe exact de upstream-Avalon-repo/branch `qwen4-fixes-2026-12-05` zich gedraagt (kan online bekeken worden).
- Runtime-gedrag op echte hardware (LXC, GPU) — kan niet getest worden vanaf Windows; alleen statisch lezen.

## 10. Diepgang: memlock — veld $4 (soft) vs $5 (hard)

### 10.1 De bron: `/proc/1/limits`

Elk proces heeft een resource-limit-tabel; PID 1 is in de LXC de container-init en is de
canonieke "container-waarde" (alles in de container erft die). De regel voor memlock ziet er zo uit:

```
Limit                     Soft Limit           Hard Limit           Units
Max locked memory         unlimited            unlimited            bytes
```

`awk '/Max locked memory/{...}'` veldmapping: `$1=Max  $2=locked  $3=memory  $4=SOFT  $5=HARD  $6=units`.

### 10.2 De drie plekken waar gelezen wordt

| Plaats | Regel | Veld | Gedrag als niet-unlimited |
|---|---|---|---|
| `install.sh` | 13–14 | **$4 (soft)** | `die` — installatie stopt vóór de bootstrap; melding bevat directe herstelstappen |
| `host/install-ct.sh` | 18 (gebruikt in 23, 25–26) | **$4 (soft)** | `limit_ok()` vals → CT (her)starten, max 60 s wachten, anders `die` |
| `bin/avx-check.sh` | 45–47 | **$5 (hard)** | `bad` → avx-check exit 1 → bootstrap-die (tenzij `--skip-check`) |

Volgorde in de volledige installflow: `install.sh` ($4-poort) → `avx-auto.sh` → `avx-bootstrap.sh`
(stap "controle" draait `avx-check.sh`, $5-poort). Omdat $4 vóór de check al doorgelaten is, kan de
$5-check in de installflow niet meer falen — hij is daar **redundant** en alleen waardevol bij
losse diagnostiek (`avx-check` hands-on), en dan is het de zwakkere van de twee poorten.

### 10.3 Semantiek: wat doen soft/hard?

- De kernel hanteert de **soft** limit wanneer geheugen page-gelockt wordt: de locking-accounting
  (`mm->locked_vm`) wordt tegen de *soft* `RLIMIT_MEMLOCK` van het aanroepende proces getoetst;
  daarboven faalt het (zoals `mlock()`). De ROCm/HSA-engine registreert tientallen GB gepind
  geheugen bij de GPU-driver (zie commentaar in `host/proxmox-lxc.conf`) — dus de soft limit is
  de operationeel relevante.
- De **hard** limit begrensd alleen hoe hoog soft kan; hard verhogen vergt `CAP_SYS_RESOURCE`.
- Kernelinvariant: soft ≤ hard. Dus **$4=unlimited ⟹ $5=unlimited** (de install.sh-poort is
  strikter), maar **niet** andersom.

### 10.4 Het divergentie-venster

- Enig scenario waarin de twee checks uit elkaar lopen: **soft beperkt + hard unlimited**.
  `avx-check.sh` geeft dan groen licht terwijl `install.sh`/`install-ct.sh` weigeren.
  Andersom (hard beperkt, soft unlimited) is per invariant onmogelijk.
- Zo kom je er alleen met asymmetrische config: een `soft:hard`-notatie in
  `lxc.prlimit.memlock` (indien PVE/LXC die syntax ondersteunt) of host-level asymmetrie.
  De normale PVE-weg — `lxc.prlimit.memlock: unlimited` als één waarde — stelt **beide** in,
  dus in de standaardflow sluiten de checks op elkaar aan.
- **Conclusie: latente inconsistentie, geen actief bug** in het supported pad.

### 10.5 Is de PID-1-poort überhaupt nodig?

- `systemd/avalon-xtx.service` regel 15 zet `LimitMEMLOCK=infinity`: systemd (manager draait als
  root met CAP_SYS_RESOURCE) stelt soft én hard in op unlimited voor het service-proces,
  **ongeacht** de PID-1-waarden. Het server-proces is dus altijd gedekt.
- De PID-1-poort is daarmee een grove container-healthcheck ("is de LXC überhaupt goed
  geconfigureerd?"), niet wat runtime afdwingt. Verdedigbaar als vroege, duidelijke foutmelding.
- Minor: de foutmelding van `avx-check.sh` toont de *hard*-waarde als "memlock van de container" —
  in het divergentiescenario zou dat de soft-waarde (de echte bottleneck) moeten tonen.

### 10.6 De herstelroute zoals het project die ontworpen heeft

1. `lxc.prlimit.memlock: unlimited` als **eerste regel** van `/etc/pve/lxc/<CTID>.conf`
   (boven elke `[sectie]`); werkt vanaf de volgende container-start.
2. `host/set-memlock.sh` doet precies die ene regel (idempotent, geen stop/start).
3. `host/install-ct.sh` automatiseert: regel invoegen → zo nodig CT stoppen/starten →
   max 60 s wachten op `limit_ok()` ($4) → pas dan installatie starten.
4. Community-bevestiging (fora/blogs): dit is de standaardvereiste voor ROCm/LLM in PVE LXC;
   ohne die regel falen GPU-gepinde allocaties. (Officiële pve-docs-pagina gaf bij fetch een 404;
   bronnen: Proxmox-forum + verscheidene ROCm-in-LXC write-ups.)

### 10.7 Als je het zou aligneren (NOTITIE — op instructie nog geen wijziging)

- ~~`avx-check.sh` regel 45: `$5` → `$4` (of beide velden controleren), zodat check en installer
  dezelfde lat hanteren.~~ → **Uitgevoerd 2026-12-07 (door gebruiker):** nu beide velden
  ($4 en $5), melding toont soft/hard. Lat komt gelijk met `install.sh`.
- Sterker: na installatie ook het **service-proces** zelf verifiëren
  (`systemctl show avalon-xtx-rdna3 -p LimitMEMLOCK` of `/proc/$(pidof llama-server)/limits`).
  → Niet toegepast (optioneel).
- Foutmelding van `avx-check.sh` zo aanpassen dat hij de zachte limit meldt wanneer die afwijkt.
  → Gedeeltelijk uitgevoerd: de melding toont nu beide waarden `${ml1}/${ml2} (soft/hard)`.

**Antwoord op de open vraag van de gebruiker** ("of de service bij een asymmetrische instelling
toch werkt"): ja, waarschijnlijk wél — §10.5: het service-unit zet `LimitMEMLOCK=infinity`, en
systemd (root, CAP_SYS_RESOURCE) stelt soft én hard in voor het server-proces, ongeacht de
PID-1-waarden. De PID-1-controle is een container-brede healthcheck, niet de runtime-aftvraging.

---

## Track-log

- [x] 2026-12-07 — Volledige eerste leesronde: alle 18 bestanden gelezen (install.sh, variant.env,
      avx.conf.example, 9× bin/, 3× host/, 3× systemd/). Geen wijzigingen aan codebase.
- [x] 2026-12-07 — Bevindingen opgeschreven (dit bestand).
- [x] 2026-12-07 — Diepgang memlock ($4 soft vs $5 hard) op verzoek gebruiker; zie §10.
      Semantiek geverifieerd via kernel-knownledge + community-bronnen (officiële pve-docs gaf 404).
      Conclusie: latente inconsistentie (check is zwakker dan installer), geen actief bug in
      standaardflow; aligneer-optie genoteerd in §10.7, noch uitgevoerd.
- [x] 2026-12-07 — Gebruiker heeft alle vier de inconsistenties zelf verholpen in drie bestanden
      (`avx.conf.example`, `bin/avx-check.sh`, `bin/avx-update.sh`); statisch nagekeken en
      bevestigd. Syntax/logica door gebruiker getest; installatie nog niet opnieuw gedraaid.
      Let op: geen bash/WSL op deze machine → hier geen `bash -n` mogelijk.
- [x] 2026-12-07 — Restpunt `avx-check.sh:54` opgelost door gebruiker (`df -Pk "$dd"`); nagelopen
      en correct bevonden (zie §8.3). Alle vier de inconsistenties + dit restpunt zijn gesloten.
- [ ] Installatie is nog niet opnieuw gedraaid na deze wijzigingen (door gebruiker gemeld).
- [ ] `bin/avx-check-1.sh` verwijderen (byte-identiek duplicaat, artifact van het kopieerwerk;
      zie §8.5). Wacht op instructie van gebruiker.
- [ ] Eventueel: upstream-repo `freriadoc/Avalon` en `proaiopt/avalon-xtx-rdna3` online vergelijken
      met deze zip (refs, verschillen).
- [ ] Eventueel: doorvragen bij de gebruiker wat het volgende onderzoeksstap is.