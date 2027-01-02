# LIVE-USB-CHECKLIST.md — runbook per maszyna-kandydat (przed instalacją na dysk)

> Krótka checklista dla kandydatów na laptopowy daily driver (ranking i pełne werdykty:
> [DAILY-DRIVER-AUDIT.md](DAILY-DRIVER-AUDIT.md)). Bootstrap live media, pętla fix→pull→re-run
> i „co wysłać gdy padnie" są w [LIVE-TEST.md](LIVE-TEST.md) — ten plik ich NIE dubluje.

## Pierwsza instalacja na sprzęcie: kolejność

Bootstrap nośnika jest w [README](../README.md) (kroki 1–4), tu tylko to, czego łatwo nie zauważyć. Kroki oznaczone „VM”
sprawdzone 02.01.2027 w maszynie wirtualnej z prawdziwym memstickiem 15.2, reszta czeka na sprzęt.

1. **Kopia danych i drugi dysk odłączony,** jeśli są na nim ważne dane. Instalator zawsze kasuje cały wybrany dysk.
2. **Pełny memstick 15.2** (nie mini), suma z `CHECKSUM.SHA256-FreeBSD-15.2-RELEASE-amd64`. Secure Boot wyłączony.
3. **Kabel albo USB-Ethernet.** Nośnik nie ma `base.txz`, więc bez sieci nie ma instalacji (VM).
4. W menu nośnika `Shell`, potem `mount -uw /` **przed wszystkim innym** (VM: bez tego `git` się nie zainstaluje) i kopia
   `/tmp` do `/usr/local/tmp.bak` z README (bez niej znika DNS).
5. `sh live-hw-check.sh` i przeczytaj FAIL-e (niżej). Potem sterownik grafiki, **zanim dysk zostanie skasowany**. Na nośniku
   go nie ma, a wolnego miejsca jest 18 MB, więc moduły idą do pamięci (VM: instalują się i wczytują; zmienne z kroku 4 README):
   ```sh
   mount -t tmpfs -o size=1g tmpfs /boot/modules
   pkg install -y drm-kmod
   kldload i915kms        # AMD: kldload amdgpu
   ```
   Konsola ma zamrugać i wrócić, a `ls /dev/dri` pokazać `card0`. Panika albo czarny ekran = nie instaluj, dysk jest nietknięty.
6. W kreatorze:
   - dysk poznaj po **modelu i numerze seryjnym**, nie po nazwie;
   - karta graficzna ma być rozpoznana z nazwy albo jako „unnamed device” z właściwym producentem; `unknown` = wybierz
     producenta ręcznie, inaczej sterownik się nie wczyta;
   - gałąź pakietów: gdy pulpitu nie ma dziś w `latest`, kreator sam powie i zaznaczy drugą (VM).
7. Po restarcie, **zanim zaczniesz ustawiać pulpit**: `kldstat | grep -E 'i915kms|amdgpu'`, `ls /dev/dri`,
   `swapinfo`, `efibootmgr | grep FreeBSD`, `pkg check -sa`, `cat /root/POST-INSTALL-NOTES.txt`.
8. Na laptopie: `acpiconf -s 3` i powrót (ekran, klawiatura, Wi-Fi), jasność, touchpad.
9. Zapisz wynik w zgłoszeniu: model, `pciconf -lv`, co z listy nie przeszło.

## Krok 0: diagnostyka read-only — `tests/live-hw-check.sh`

Skrypt jest **POSIX `/bin/sh`** — działa na gołym live memsticku **bez** bootstrapu pkg/bash
(w przeciwieństwie do samego instalatora). Nic nie zapisuje i nie ładuje modułów bez zgody.

Na live media jako root, z siecią (patrz [LIVE-TEST.md](LIVE-TEST.md) §1 — `dhclient em0`):

```sh
fetch -o /tmp/live-hw-check.sh https://raw.githubusercontent.com/szoniu/freebsd/main/tests/live-hw-check.sh
sh /tmp/live-hw-check.sh
```

Bez sieci: przepisz z drugiego kompa albo weź z klonu repo (`tests/live-hw-check.sh`),
jeśli już zbootstrapowałeś git wg [LIVE-TEST.md](LIVE-TEST.md) §1.

- `--probe-kmods` — dodatkowo `kldload ig4 iichid` i sprawdza, czy touchpad wisi na I2C-HID
  (pełny multitouch/gesty) czy na PS/2 (degradacja). To JEDYNA akcja modyfikująca (ładuje
  moduły), dlatego opt-in.
- Werdykt gestów (twardy warunek wyboru maszyny) wymaga libinput, czyli bootstrapu pkg
  ([LIVE-TEST.md](LIVE-TEST.md) §1): `pkg install -y libinput`, potem `libinput debug-events`
  i 3-palcowy swipe → szukaj `GESTURE_SWIPE_BEGIN`.
- Exit 1 = co najmniej jeden twardy FAIL (np. WiFi MediaTek, brak S3) — czytaj podsumowanie.

## HP ProBook 450 G8 („rhel") — kandydat #1

> **UWAGA: ta maszyna JUŻ przeszła field-test instalatora na 15.1** (commity `4ed4f65` —
> mount aktywnego BE przy ZFS, `d4710c7` — seatd_group=video, DISTSITE, nota KDE Wayland).
> Instalacja ZFS + KDE działała; poniżej zostaje weryfikacja warstwy laptop/Wayland dodanej
> po tym teście.

- [ ] `sh live-hw-check.sh --probe-kmods` — oczekiwane: Intel Iris Xe PASS, AX201 PASS
  (iwlwifi, a/b/g/n/ac od 14.3), S3 do potwierdzenia, SOF/DMIC WARN (mikrofon martwy).
- [ ] Gesty: libinput debug-events (patrz wyżej) — TGL zwykle I2C-HID, ale brak świadectwa.
- [ ] Po instalacji z nową fazą `laptop`: `sysrc -n powerd_enable`, `acpiconf -s 3` + resume
  (WiFi po resume: `service netif restart wlan0`), `backlight -q` jako user (grupa video).
- [ ] niri/mango z tty: czy sesja wstaje po loginie (pam_xdg → `echo $XDG_RUNTIME_DIR`);
  na 15.x pamiętaj o regresji niri #3013 (obejście `LIBSEAT_BACKEND=consolekit2`).
- Fallback sieci: **jedyny kandydat z RJ45** — przy kaprysach WiFi instaluj po kablu.

## ThinkPad X1 Nano Gen 1 — kandydat #3 (ryzykowny)

Przed czymkolwiek (szczegóły: [DAILY-DRIVER-AUDIT.md](DAILY-DRIVER-AUDIT.md) §„X1 Nano"):

- [ ] **BIOS ≥ 1.43** + `Config → Power → Sleep State = "Linux"` — bez tego **zero suspendu**
  (FreeBSD nie ma s0ix). Potem na live: `sysctl hw.acpi.supported_sleep_state` musi pokazać S3.
- [ ] `sh live-hw-check.sh --probe-kmods` — oczekiwane: Iris Xe PASS (na 15.1 przy GPU HANG
  → drm-66-kmod), AX201 PASS, SOF WARN (DMIC = nigdy), TB/USB4 INFO (**jedyne porty to
  2× USB-C TB4 — docki martwe**; ładowanie i DP alt-mode działają).
- [ ] **Głośniki** (unknown!): `cat /dev/sndstat`, test playback; cisza → pin-quirki
  device.hints (ALC287, wzór w `lib/umpc.sh` dla GPD).
- [ ] **Gesty** (unknown): probe-kmods + libinput debug-events — to jest twardy warunek.
- [ ] Kamera: tylko webcamd/cuse (natywny uvc ~Q2 2026); fingerprint: nie.
- [ ] Po pozytywnym teście: hw-probe → bsd-hardware.info (zamyka lukę dowodową modelu)
  + YAML do homelab inventory (brak wpisu!).
- Sieć do instalacji: brak RJ45 — przejściówka USB-C Ethernet (`ure`/`cdce`).

## HP Elite Dragonfly („aerynos") — kandydat #2

- [ ] `sh live-hw-check.sh --probe-kmods` — oczekiwane: UHD 620 PASS (Gen9.5 — najdojrzalszy
  i915), **AX200 PCIe** PASS (najlepiej przetestowana karta pod iwlwifi), S3 do potwierdzenia.
- [ ] Gesty: jak wyżej (unknown do weryfikacji).
- [ ] Convertible: dotyk/tablet-mode częściowo martwy (brak IIO) — zdecyduj, czy to boli.
- [ ] Audio + SOF WARN: test głośników/jacka na live.
- Sieć do instalacji: brak RJ45 — USB-Ethernet.

## ASUS ZenBook UX425EA („chimera") — rezerwa

Ten sam krzem co ProBook #1 (i5-1135G7 Tiger Lake + Iris Xe + AX201), więc werdykty
grafiki/WiFi dziedziczy z jego field-testu. Różnice, które bolą:

- **⚠️ Dual-boot Chimera Linux (główny system) + Windows 11 na jednym NVMe 512 GB** —
  instalator robi TYLKO whole-disk: instalacja = utrata OBU systemów (w tym aktywacji
  Win11; powrót tylko przez cloud recovery). Backup wszystkiego PRZED startem.
- **Brak RJ45** — bootstrap wyłącznie przez przejściówkę USB-Ethernet (`ure`/`cdce`)
  albo USB-tether z telefonu. Kup/pożycz zanim ruszysz z domu.
- [ ] `sh live-hw-check.sh --probe-kmods` — oczekiwane: Iris Xe PASS (na 15.1 przy
  GPU HANG → drm-66-kmod), AX201 PASS (iwlwifi, a/b/g/n/ac od 14.3; BT martwy),
  SOF WARN (DMIC — mikrofon wewnętrzny martwy na zawsze).
- [ ] **S3 (unknown!):** `sysctl hw.acpi.supported_sleep_state` — ASUS-y z ery TGL
  bywają s0ix-only; brak S3 = **zero suspendu** (s2idle nie ma także w 15.2). To może być
  powód, żeby zostać przy ProBooku.
- [ ] **Głośniki** (unknown): `cat /dev/sndstat` + test playback (jack powinien działać).
- [ ] **Gesty**: probe-kmods + libinput debug-events → `GESTURE_SWIPE_BEGIN` na 3 palce
  (touchpad ELAN po I2C-HID — rokuje, brak świadectwa). **NumberPad w touchpadzie nie
  zadziała** (ASUS-owy sterownik tylko w Linuksie) — licz się z tym.
- [ ] Po pozytywnym teście: hw-probe → bsd-hardware.info + aktualizacja
  `homelab/inventory/hardware/asus-zenbook-ux425ea.yaml` (sekcja `system:`).

## Wspólne (każda maszyna, po czystym przejściu live-hw-check)

1. Sterownik grafiki na live (krok 5 wyżej) — konsola musi przełączyć się bez paniki; dopiero potem instalacja.
2. WiFi: asocjacja + `iperf3` (oczekiwane ~100–200 Mbps na ac — to norma, nie bug).
3. Pełny przebieg instalatora wg [LIVE-TEST.md](LIVE-TEST.md) (§2 pętla, §3 watch-list).
4. Po instalacji: przeczytaj `/root/POST-INSTALL-NOTES.txt` (suspend/backlight/touchpad/WiFi
   — sekcje fazy `laptop`).
