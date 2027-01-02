# FreeBSD TUI Installer

Interaktywny installer **FreeBSD** z interfejsem TUI (gum/dialog). Przeprowadza za rękę przez cały proces instalacji — od układu dysku po działający desktop. Po awarii: `bash install.sh --resume` wznawia od ostatniego checkpointu, bez ponownego nagrywania pendrive'a.

Wierny port **rodziny instalatorów szoniu** (bliźniacze: `alpine`, `chimeraos`, `gentoo`, `nixos`, `porteux`, `void`) przełożony z idiomów Linuksa na FreeBSD. Ten sam `bash` + [`gum`](https://github.com/charmbracelet/gum), ten sam przepływ ekranów, to samo menu recovery `try()`, ten sam model checkpoint/resume. Zmienia się podłoże:

- **Instalacja bazy** robi `bsdinstall(8)` w trybie *scripted* — nasz TUI generuje plik `bsdinstall script` (PREAMBLE z przypisaniami zmiennych + chrootowany SETUP SCRIPT) i go uruchamia.
- **Post-install** (grafika, desktop, quirki sprzętowe, dodatki, finalize) leci jako nasze własne fazy, które wchodzą do świeżo zainstalowanego systemu w `/mnt` przez `chroot_exec`/`chroot_pkg`.
- **Pakiety** to `pkg`, nie `xbps`/`portage`/`apt`. Usługi przez `rc.conf` (`sysrc`), nie runit/systemd. Bootloader to EFI loader FreeBSD, nie GRUB. System plików: **ZFS** (z boot environments) albo UFS — żadnego ext4/btrfs.

> Pełne uzasadnienie każdej decyzji specyficznej dla FreeBSD: [`docs/DESIGN.md`](docs/DESIGN.md).
> Runbook testu na żywym sprzęcie: [`docs/LIVE-TEST.md`](docs/LIVE-TEST.md). Status: [`docs/HANDOFF.md`](docs/HANDOFF.md).
> **Zanim wymażesz dysk:** checklist sprzętowy na live USB — [`docs/LIVE-USB-CHECKLIST.md`](docs/LIVE-USB-CHECKLIST.md) + `tests/live-hw-check.sh` (krok [5](#5-sprawdź-sprzęt-zanim-wymażesz-dysk) niżej). Co realnie działa na FreeBSD jako daily driver: [`docs/DAILY-DRIVER-AUDIT.md`](docs/DAILY-DRIVER-AUDIT.md).

> ## Drugi dysk w komputerze
>
> Wersje sprzed 31.12.2026 niszczyły dane na **innym** dysku niż wybrany: formatowały partycję EFI drugiego dysku z FreeBSD i wpisywały wymianę po nazwie dysku, którą po dołożeniu dysku przejmuje inny. Teraz każda instalacja daje partycjom etykiety, których nie ma żaden inny dysk, i tylko one są w `/etc/fstab`. Cudzych pul i otwartych zaszyfrowanych dysków też już nie odłącza. Sprawdzone na dwóch dyskach w maszynie wirtualnej z prawdziwym `bsdinstall` 15.1, na prawdziwym sprzęcie jeszcze nie.
>
> Instalator **odmawia**, zanim czegokolwiek dotknie, gdy:
>
> - **wybrany dysk to nośnik, z którego działa,** albo nazwa w pliku ustawień nie jest nazwą całego dysku;
> - **plik ustawień prosi o dual-boot** (`PARTITION_SCHEME` inny niż `auto`): ta wersja zawsze kasuje cały dysk;
> - **dysk nie jest pusty, a nikt nie potwierdził kasowania:** `--install` pokazuje dysk z modelem i numerem seryjnym i czeka na wpisanie `YES`. Z `--non-interactive` odmawia, chyba że dodasz `--erase <dysk>`;
> - **wybierasz ZFS, na innym dysku jest FreeBSD albo partycja EFI o etykiecie `efiboot0`, a `zfsboot` na nośniku jest inny niż znany instalatorowi** (inne wydanie FreeBSD niż 15.1 i 15.2): nie wiadomo, którą partycję by sformatował. UFS tego nie dotyczy.
>
> **System zainstalowany starszą wersją** ma wymianę po nazwie dysku (`grep swap /etc/fstab` pokazuje np. `/dev/nda0p3`). Zanim dołożysz drugi dysk, zamień wpis na etykietę: `gpart modify -i 3 -l wymiana-moj nda0`, potem w `/etc/fstab` `/dev/gpt/wymiana-moj`, a przy szyfrowanej `/dev/gpt/wymiana-moj.eli`. Numer partycji sprawdź przez `gpart show -p`.
> Po awarii używaj `--resume`: `--install` zaczyna od nowa.

## Krok po kroku (od zera do działającego systemu)

> **Gdzie fizycznie, skąd zdalnie.** Kroki **1–3b wykonujesz przy maszynie** (klawiatura + ekran targetu) — to kura-i-jajko: bez sieci i działającego `sshd` nie ma jak się połączyć. Od **kroku 4 (bootstrap) możesz już działać przez SSH** z innej maszyny — montowanie tmpfs na `/usr/local` i `/tmp` nie rusza działającego `sshd` (klucze/config są w `/etc`), więc sesja nie pada. Jeśli nie chcesz zdalnie — pomiń §3b i zrób wszystko na targecie; też zadziała.

### 0. Zanim zaczniesz (planowanie — przy biurku, nie przy targecie)

Cztery rzeczy, które musisz załatwić PRZED włożeniem pendrive'a, bo przy targecie będzie za późno:

1. **Cały dysk docelowy zostanie wymazany.** v0.1 robi wyłącznie whole-disk auto layout — dual-boot side-by-side jest **niepodłączony** (szczegóły: [Znane ograniczenia](#znane-ograniczenia--jeszcze-niewspierane)). Jeśli na maszynie jest system, którego nie chcesz stracić (Linux, Windows — łącznie z jego aktywacją), **zrób backup teraz**. Instalator pokazuje, co jest na dysku, i czeka na wpisanie `YES`, ale nie każdy system rozpozna.
2. **Laptop bez portu RJ45? Przygotuj przejściówkę USB-Ethernet** (`ure`/`cdce`) albo kabel do USB-tetheringu z telefonu. Bootstrap instalacji **wymaga sieci kablowej** — WiFi na live media nie jest wspieraną ścieżką, nawet na chipach Intel, które w zainstalowanym systemie działają (WiFi konfigurujesz dopiero w kroku [7](#7-po-pierwszym-boocie)).
3. **Secure Boot → wyłącz w firmware.** FreeBSD nie ma odpowiednika MOK/shim z rodziny Linux; przy włączonym Secure Boot loader w ogóle się nie uruchomi.
4. **Sprawdź, czego FreeBSD na Twoim laptopie NIE potrafi** — zanim zainwestujesz wieczór: mikrofon wewnętrzny (DMIC/SOF) i Bluetooth-audio martwe, WiFi max 802.11ac, docki Thunderbolt nie działają, suspend tylko przy S3 w firmware. Werdykty per maszyna: [`docs/DAILY-DRIVER-AUDIT.md`](docs/DAILY-DRIVER-AUDIT.md).

### 1. Przygotuj bootowalny pendrive (memstick)

FreeBSD rozprowadza obraz **`*-memstick.img`** (NIE plik ISO). Pobierz **pełny memstick amd64** — nie mini-memstick, na którym brakuje miejsca. **Internet jest potrzebny także z pełnym:** nośnik 15.1 i 15.2 nie ma już `base.txz` i `kernel.txz` (baza leży na nim w pakietach, których ten instalator nie używa), więc instalator pobiera je z `download.freebsd.org`:

- Oficjalnie: https://www.freebsd.org/where/ → **Get FreeBSD** → **amd64**
- Bezpośredni katalog (podstaw wersję na końcu ścieżki — `15.2/`, `14.5/`): https://download.freebsd.org/releases/amd64/amd64/ISO-IMAGES/

Wybierz wydanie **15.2**: cała instalacja (ZFS i UFS) sprawdzona 02.01.2027 w maszynie wirtualnej z prawdziwego memsticka. Na sprzęcie instalator był dotąd na 15.1 (ProBook 06.2026, X1 Titanium 08.2026). 14.x powinien obsłużyć, ale nikt tego na nośniku nie próbował (decyzja 02.11.2026, #14); repozytoria nazywają się tam inaczej (`FreeBSD`, `FreeBSD-kmods`), więc przy `latest` zostałoby włączone także `quarterly`, a 15.0 nie ma już do pobrania. Plik: `FreeBSD-15.2-RELEASE-amd64-memstick.img` (pełny memstick; mini-memstick nie ma miejsca na distsety, #23). Wersji nie podajesz instalatorowi: `drm-kmod` bierze na 15.1 i 15.2 `drm-612`, a moduły jądra pochodzą z repozytorium zbudowanego dla tego wydania.

#### Nagranie przez `dd` (Linux)

> **`dd` nie pyta o potwierdzenie i kasuje cel bez ostrzeżenia.** Pomyłka w `of=` = wymazany dysk systemowy. Najpierw **na 100% ustal nazwę pendrive'a**, dopiero potem pisz.

**1. Znajdź urządzenie pendrive'a.** Wypisz dyski PRZED i PO włożeniu pendrive'a — nowy wpis to on:

```bash
lsblk -o NAME,SIZE,MODEL,TRAN,MOUNTPOINTS
```

Pendrive rozpoznasz po rozmiarze i `TRAN=usb` (np. `sdb`, `sdc`). Dysk systemowy to zwykle `nvme0n1` lub `sda` (`TRAN=nvme`/`sata`). Cel to **całe urządzenie** (`/dev/sdb`), **nie** partycja (`/dev/sdb1`). Alternatywnie zaraz po włożeniu: `dmesg | tail` pokaże `sdX ... USB`.

**2. Odmontuj auto-zamontowane partycje** (środowisko graficzne montuje pendrive samo — `dd` do podmontowanego nośnika może się wywalić):

```bash
sudo umount /dev/sdX*    # podstaw swoje sdX; gwiazdka = wszystkie partycje
```

**3. Zapisz obraz** (podstaw `sdX`; `conv=fsync` wymusza zrzut na dysk przed końcem):

```bash
sudo dd if=FreeBSD-15.2-RELEASE-amd64-memstick.img of=/dev/sdX bs=4M status=progress conv=fsync
```

Jeśli pobrałeś skompresowane `.img.xz`, rozpakuj w locie (bez rozpakowywania na dysk):

```bash
xzcat FreeBSD-15.2-RELEASE-amd64-memstick.img.xz | sudo dd of=/dev/sdX bs=4M status=progress conv=fsync
```

**4. Dosynchronizuj i sprawdź.** `sync` opróżnia bufory; `lsblk` powinno teraz pokazać partycje FreeBSD na pendrive:

```bash
sync && lsblk -o NAME,SIZE,LABEL /dev/sdX
```

Zobaczysz partycje typu `efi` i `FreeBSD_Install` — wtedy pendrive jest gotowy do bootowania. Możesz wyjąć.

> macOS: to samo, ale urządzenie to `/dev/diskN` (znajdź przez `diskutil list`), odmontuj `diskutil unmountDisk /dev/diskN`, pisz na `/dev/rdiskN` (raw, szybsze). Windows: [Rufus](https://rufus.ie) (tryb **DD Image**) lub [balenaEtcher](https://etcher.balena.io).

### 2. Bootuj z pendrive

- Wejdź do BIOS/UEFI (zwykle F2, F12, Del przy starcie), ustaw boot z USB.
- **Secure Boot wyłączony?** (krok 0) — przy włączonym loader się nie uruchomi.
- Wybierz **UEFI** (nie Legacy/CSM), chyba że celowo instalujesz w trybie BIOS.
- **Snapdragon / ARM64** (Surface Pro 11. gen, Laptop 7. gen): instalator wykryje i **ODMÓWI** — jest tylko amd64.

W menu bootloadera FreeBSD **nie wciskaj nic** — pozwól odliczyć (opcja 1, Multi-user/Install). Gdy pojawi się menu instalatora `[ Install ] [ Shell ] [ Live System ]`, wybierz **`Shell`** — to właściwy live shell (`#`), w którym robisz bootstrap (krok 4).

> **„Gdzie jestem?" — nie pomyl promptów.** Jeśli zobaczysz `OK`, to **NIE** live shell, tylko prompt **loadera** (forth) — wpadasz w niego, wybierając „Escape to loader prompt"; uniksowe komendy dają tam „unknown command". Wpisz **`boot`**, żeby dokończyć start, potem wybierz `Shell`.
>
> | Prompt | Gdzie jesteś | Co zrobić |
> |---|---|---|
> | `OK` | loader (forth), przed startem OS | `boot` |
> | menu `[Install] [Shell] [Live System]` | bsdinstall | wybierz `Shell` |
> | `#` | live shell (root) | tu robisz bootstrap (krok 4) |

### 3. Połącz się z internetem — KABLEM

> **Ostrzeżenie WiFi — przeczytaj najpierw.** Na **GPD Pocket 4** i kilku modelach **Microsoft Surface** wbudowany chip WiFi **nie ma sterownika FreeBSD** (tabele niżej). Na tych maszynach **nie postawisz** WiFi na live media — użyj **kabla Ethernet lub przejściówki USB-Ethernet** (albo USB-tether z telefonu). Laptop bez RJ45: przejściówka z kroku 0. WiFi w **zainstalowanym** systemie (chipy Intel dostają je automatycznie) konfigurujesz w kroku [7](#7-po-pierwszym-boocie).

Jako `root` w Live Shell:

```sh
ifconfig -l            # znajdź interfejs
dhclient em0           # podstaw swój: igb0 / re0 / ure0 / ...
```

### 3b. (Opcjonalnie) Zdalny podgląd przez SSH

Chcesz prowadzić instalację z innej maszyny (wygodniej niż na ekranie targetu)? Na live media jako `root`, gdy sieć już stoi:

```sh
mount -uw /                                          # live root jest RO — BEZ tego passwd się nie utrwala ani sshd nie zapisze kluczy/configu
passwd                                               # ustaw hasło roota (live nie ma żadnego; bez hasła sshd odbije PAM)
echo 'PermitRootLogin yes' >> /etc/ssh/sshd_config   # domyślnie sshd nie wpuszcza roota po haśle (prohibit-password)
service sshd onestart                                # start sshd (wygeneruje brakujące klucze hosta w /etc/ssh)
ifconfig em0 | grep 'inet '                          # odczytaj IP targetu (podstaw swój iface)
```

> **`mount -uw /` jest kluczowe.** Live root montuje się read-only: bez przemontowania na RW `passwd` nie zapisze się do `/etc/master.passwd` (root zostaje bez hasła → `ssh` zwraca „PAM authentication error"), `echo >> sshd_config` daje „Read only file system", a `service sshd onestart` nie wygeneruje kluczy hosta. Memstick to fizyczny UFS, więc `mount -uw /` działa. **Gdyby sypnął** (rzadkie buildy z root na md(4)): nie utrwalisz hasła — wejdź na klucz publiczny, startując sshd bez edycji configu:
> ```sh
> ssh-keygen -t ed25519 -f /tmp/hk -N ''      # klucz hosta w zapisywalnym /tmp
> mkdir -p /tmp/ssh && cat >> /tmp/ssh/authorized_keys   # wklej swój ~/.ssh/id_*.pub z dev, Ctrl-D
> /usr/sbin/sshd -o PermitRootLogin=yes -o AuthorizedKeysFile=/tmp/ssh/authorized_keys -h /tmp/hk
> ```

Z maszyny dev: `ssh root@<IP-targetu>`. **Odpalaj instalator w `tmux`** (doinstaluj `tmux` w kroku 4, potem `tmux`), żeby zerwane SSH nie ubiło instalacji — po rozłączeniu wrócisz przez `tmux attach`. Z drugiej zakładki tmux podglądasz log: `tail -f /tmp/freebsd-installer.log`.

### 4. Bootstrap warstwy shell + klon repo

Live media FreeBSD ma root **tylko do odczytu**, tylko `/bin/sh` (ash, *nie* bash), `pkg` niezbootstrapowany i pusty/RO `/usr/local`. Trzeba położyć zapisywalną nakładkę i zbootstrapować warstwę shell:

```sh
# 0) Nośnik do zapisu: bez tego pakiet git się nie zainstaluje (zakłada konto w /etc):
mount -uw /

# 1) Większe /usr/local i /tmp, ZACHOWUJĄC resolv.conf (leży w /tmp):
mount -t tmpfs -o size=1g tmpfs /usr/local
mkdir -p /usr/local/tmp.bak && cp -a /tmp/. /usr/local/tmp.bak/
mount -t tmpfs -o size=512m tmpfs /tmp
cp -a /usr/local/tmp.bak/. /tmp/ && rm -rf /usr/local/tmp.bak

# 2) DNS:
[ -s /etc/resolv.conf ] || echo 'nameserver 1.1.1.1' > /etc/resolv.conf

# 3) pkg + warstwa shell. TMPDIR + baza/cache pkg na zapisywalnym tmpfs — inaczej
#    duży katalog repo (zwł. 15.x) przepełnia ciasny live-tmpfs na /var:
mkdir -p /usr/local/pkg/db /usr/local/pkg/cache
export TMPDIR=/usr/local PKG_DBDIR=/usr/local/pkg/db PKG_CACHEDIR=/usr/local/pkg/cache
pkg bootstrap -fy && pkg update -f && pkg install -y bash gum git tmux

# 4) Środowisko konsoli dla gum na vt(4):
export TERM=xterm-256color LANG=en_US.UTF-8 LC_CTYPE=en_US.UTF-8

# 5) Klon repo:
git clone https://github.com/szoniu/freebsd.git /tmp/installer
```

> **NIE uruchamiaj jeszcze instalatora.** Najpierw krok 5 — read-only diagnostyka sprzętu. Dysk na tym etapie jest wciąż nietknięty.

Pułapki:

- **Remount `/tmp` jako tmpfs WYMAZUJE `resolv.conf`** (`/etc/resolv.conf` to dowiązanie do `/tmp/bsdinstall_etc/`), jeśli nie skopiujesz go z powrotem — krok 1 to robi. Bez kopii `pkg` kończy się na „Transient resolver failure”. Ratunek: `umount /tmp` i krok 1 jeszcze raz.
- **`pkg install` mówi „PRE-INSTALL script failed” i nie ma `git`:** pominięty krok 0. `mount -uw /`, potem `pkg install -y git`. Same „POST-INSTALL script failed” z „indexinfo: not found” nic nie psują (spis stron `info`).
- **`/var` na live media to ciasny tmpfs**, a `pkg` domyślnie pisze tam katalog repo (`/var/db/pkg`) i cache (`/var/cache/pkg`). Duży katalog binarnego repo (zwł. 15.x) go przepełnia → `pkg: ... database or disk is full`. Krok 3 przekierowuje `PKG_DBDIR`/`PKG_CACHEDIR` na większy tmpfs (`/usr/local`). Te zmienne dotyczą TYLKO bootstrapu live — instalator odcina je w nowym systemie (`chroot_pkg` i skrypt dla `bsdinstall`), więc baza pakietów targetu zawsze ląduje w jego `/var/db/pkg`.
- `bash`/`gum`/`git` lądują w **`/usr/local/bin`**, nie `/bin` — dlatego każdy skrypt ma shebang `#!/usr/bin/env bash`. Plików `lib/*.sh` nie uruchamiaj wprost; są *source'owane*.
- Konsola vt(4) renderuje 16 kolorów; `gum` degraduje się łagodnie, ale wymaga **locale UTF-8** (krok 4).
- **Repo pkg zablokowane, ale GitHub działa?** Statyczna binarka `gum` dla FreeBSD/amd64 jest bundlowana w `data/gum.tar.gz` (asset `gum_0.17.0_Freebsd_x86_64.tar.gz`, uwaga na kapitalizowane `Freebsd`); instalator wypakowuje ją sam, więc twardo potrzebujesz tylko `bash` + `git`.

### 5. Sprawdź sprzęt, zanim wymażesz dysk

Repo zawiera **POSIX-owy skrypt diagnostyczny** do uruchomienia z live shella (działa na gołym `/bin/sh`, przed bootstrapem basha — wystarczy krok 3 z siecią, żeby sklonować repo, albo pendrive z wgraną kopią):

```sh
sh /tmp/installer/tests/live-hw-check.sh          # read-only diagnostyka, nic nie zmienia
sh /tmp/installer/tests/live-hw-check.sh --probe-kmods   # dodatkowo spróbuje kldload (ig4/iichid itp.)
```

Skrypt wypisuje PASS/FAIL/INFO per komponent: **GPU** (klasa/vendor → który drm-kmod), **WiFi** (chipset → werdykt: Intel iwlwifi OK / MediaTek MT7922 martwy), **suspend** (`hw.acpi.supported_sleep_state` — jest S3 czy nie), **bateria**, **audio** (w tym ostrzeżenie SOF/DMIC: na laptopach z Intel Smart Sound wewnętrzny mikrofon NIE zadziała — używaj jacka/USB), **touchpad I2C** (warunek pełnych gestów multitouch), **Thunderbolt/USB4** (brak wsparcia — docki TB nie działają), dyski docelowe.

Werdykty per maszyna-kandydat (ProBook 450 G8 — przetestowany w polu; ThinkPad X1 Nano Gen 1 — wymaga BIOS ≥1.43 + Sleep="Linux"; HP Elite Dragonfly) i interpretacja wyników: [`docs/LIVE-USB-CHECKLIST.md`](docs/LIVE-USB-CHECKLIST.md).

Twardy FAIL (exit 1 — np. WiFi bez sterownika, brak S3, którego potrzebujesz)? To ostatni moment na bezbolesny odwrót — dysk jest wciąż nietknięty.

### 6. Uruchom instalator

```sh
bash /tmp/installer/install.sh
```

(Przez SSH: najpierw `tmux`, w nim instalator — patrz §3b. Po zerwanej sesji: `tmux attach`; po padzie instalatora: `bash /tmp/installer/install.sh --resume`.)

Wizard poprowadzi Cię przez ekrany: sprzęt → dysk → system plików (ZFS/UFS) → swap → sieć → locale → GPU → **desktop** → user → dodatki → **summary**. Nic nie jest zapisywane na dysk aż do summary — instalacja rusza dopiero po wpisaniu `YES` i odliczeniu. Przy wyborze desktopu przeczytaj caveaty FreeBSD w tabeli [Menu desktopów](#menu-desktopów) (najważniejszy: **KDE z SDDM = tylko sesja X11**).

Wszystkie tryby uruchomienia:

```sh
bash install.sh                  # pełny przebieg: wizard, potem instalacja
bash install.sh --configure      # tylko wizard — zapisuje .conf, nic nie instaluje
bash install.sh --install        # tylko instalacja, z istniejącego configu
bash install.sh --resume         # wznów przerwaną instalację (skan checkpointów)
bash install.sh --dry-run        # przejdź cały przepływ BEZ operacji destrukcyjnych
bash install.sh --config FILE    # użyj konkretnego pliku konfiguracji
bash install.sh --force          # kontynuuj mimo nieudanych prerequisite-checków
bash install.sh --non-interactive  # przerwij na każdym błędzie (bez menu recovery)
bash install.sh --install --erase nda0  # zgoda na skasowanie tego dysku, bez pytania
```

Po komunikacie o zakończeniu: wyjmij pendrive i zrestartuj do zainstalowanego systemu.

### 7. Po pierwszym boocie

Kolejność nieprzypadkowa — najpierw notatki, potem sieć, potem desktop:

1. **Zaloguj się i przeczytaj `/root/POST-INSTALL-NOTES.txt`** (jako root: `su -`, albo `doas cat /root/POST-INSTALL-NOTES.txt`). Instalator zapisuje tam notatki **konkretnie dla Twojej maszyny**: stan WiFi, suspend, backlight, touchpad, quirki urządzenia. Ten plik > ta sekcja.
2. **WiFi (chipy Intel — AX200/AX201/AX211 itp.):** instalator już wpisał `if_iwlwifi` + `wlan0` (WPA/SYNCDHCP) do `rc.conf` i zostawił szablon **`/etc/wpa_supplicant.conf`** (0600). Uzupełnij w nim SSID i hasło, potem:
   ```sh
   service netif restart wlan0
   ```
   `iwlwifi` = **802.11 a/b/g/n/ac od 14.3** (LinuxKPI); ax/Wi-Fi 6 w toku (FreeBSD Foundation, 2026) — realnie ~100–200 Mbps, to norma, nie usterka. **Realtek/Atheros**: wykryte, ale nie auto-skonfigurowane (nazwa modułu niejednoznaczna: rtw88 vs rtw89, ath vs ath10k) — przepis masz w POST-INSTALL-NOTES.
3. **Sieć przewodowa działa od razu** — instalator wpisał `ifconfig_DEFAULT="DHCP"`, więc dowolny interfejs Ethernet bez własnego configu dostaje DHCP. Doraźnie: `doas dhclient <iface>`.
4. **KDE: ekran logowania to `ly`** na konsoli tekstowej. Przyjmuje tylko znaki ASCII, więc hasło bez polskich liter. Strzałkami wybierz sesję „Plasma (X11)” albo „Plasma (Wayland)”; gdy Wayland nie wstanie, X11 jest pewniejszy. SDDM instaluje się tylko z `DISPLAY_MANAGER='sddm'` w pliku ustawień i wtedy działa wyłącznie X11 (nota pod [Menu desktopów](#menu-desktopów)). **Aplet sieci Plasmy bywa „ślepy”** i pokazuje *brak sieci*, bo FreeBSD nie używa NetworkManagera: łączność sprawdzaj przez `ping`, Wi-Fi ustawiaj przez `wpa_supplicant`/`rc.conf`.
5. **ZFS: masz już baseline** — instalator utworzył boot environment `freebsd-install-baseline` (powrót do stanu świeżej instalacji = `bectl activate freebsd-install-baseline` + reboot). Przed każdą większą zmianą systemu rób własny: `bectl create <nazwa>` — patrz [Boot environments](#boot-environments-zfs-rollback-jako-feature).
6. **(Opcjonalnie) dotfiles:** `git clone https://github.com/szoniu/dotfiles.git ~/dotfiles && cd ~/dotfiles && ./bootstrap.sh` — wizard ma pełną gałąź FreeBSD (pkg), łącznie z Claude Code przez Linuxulator i przewodnikiem aktualizacji 14.x→15.x.

## Menu desktopów

Ekran desktopu oferuje jeden wybór (radiolist). Caveat FreeBSD jest pokazany inline, żebyś widział trade-off przed wyborem. Display managery i obsługa „seat" w Waylandzie różnią się ostro od Linuksa — **nie ma systemd-logind**; sesje Wayland startują przez **`seatd`**, a user musi mieć dostęp do jego socketu. Uwaga: na aktualnym `seatd` socket jest własnością grupy `seatd_group` (domyślnie **`video`**), a **nie** nieistniejącej grupy `_seatd` (`pw groupmod _seatd` zwraca „unknown group"); instalator pinuje `seatd_group=video` i dba, by user był w `video`.

| Wybór | Stack | Caveat FreeBSD |
|---|---|---|
| **none** | Serwer, bez GUI — sama baza, login tty | Nic graficznego. |
| **KDE Plasma** | `kde` + **ly** | Sesje X11 i Wayland. Z SDDM działa tylko **Plasma (X11)** (nota niżej). Zepsute pod VirtualBox. |
| **GNOME** | `gnome` / `gnome-lite` + **GDM** (bundled) | Wymaga `proc /proc procfs rw 0 0` w fstab. |
| **Xfce** | `xfce4` + **LightDM** | Lekki, niezawodny. |
| **MATE** | `mate` / `mate-base` + **LightDM** | Tradycyjny, niezawodny; potrzebuje procfs w fstab. |
| **Cinnamon** | `cinnamon` + **LightDM** | **Tylko X11** na FreeBSD; potrzebuje procfs w fstab. |
| **LXQt** | `lxqt` + **SDDM** | Minimalny desktop Qt; potrzebuje procfs w fstab. |
| **sway** | `sway` (Wayland) | login tty przez `seatd`; **pewny binarny pkg**. |
| **niri** | `niri` (Wayland, scrollable tiling) | **pewny binarny pkg** na 14/15 amd64. |
| **Hyprland** | `hyprland` (Wayland) | **binarny pkg niespójny — może wymagać builda z portów**. |
| **Mango** | `mango` (Wayland, dwl-based tiling) | login tty przez `seatd`; **pewny binarny pkg** (Latest). Tagi w stylu dwm + efekty scenefx. |

Każdy profil graficzny ciągnie `xorg`/`wayland` + `drm-kmod` i włącza `dbus`. **`moused` jest włączany tylko przy instalacji bez desktopu (`none`)** — pod libinput/Waylandem rysowałby drugi, rozjechany kursor. Kompozytory Wayland bez DM (sway/niri/Hyprland/Mango) dostają dodatkowo **`pam_xdg` w `/etc/pam.d/login`** (XDG_RUNTIME_DIR przy logowaniu z tty) oraz komplet userlandu sesji (foot, fuzzel, mako, grim+slurp, swaylock, swaybg, portale XDG per-kompozytor, xdg-user-dirs, fonty noto-basic+dejavu; niri dodatkowo xwayland-satellite). **PipeWire to usługa USER na FreeBSD** — nie ma `pipewire_enable` w `rc.conf`; startuje per-user przez XDG autostart. `elogind` i `seatd` konfliktują, więc instalator standaryzuje na **`seatd`**.

> **KDE Plasma Wayland i SDDM (zweryfikowane na sprzęcie).** Dlatego instalator bierze `ly`, który uruchamia sesję na tej samej konsoli. Logowanie w sesję **Plasma (Wayland) z SDDM zwykle nie wstaje** i wyrzuca do ekranu logowania. W logu (`~/.local/share/sddm/wayland-session.log`) widać `kwin_wayland_drm: No suitable DRM devices have been found` — kompozytor nie przejmuje GPU spod SDDM (z SDDM-a nie dostaje aktywnego VT/seatu). To **nie regresja 15.0→15.1**, tylko długoletni, ogólnofreebsdowy problem (KDE Community Wiki notuje „SDDM may be bugged" dla Waylanda; handbook trzyma Wayland jako eksperymentalny). Udokumentowana metoda startu to **z TTY**, nie z SDDM: na wolnej konsoli (`Ctrl+Alt+F3`) `export XDG_RUNTIME_DIR=/var/run/user/$(id -u); mkdir -p "$XDG_RUNTIME_DIR"; chmod 700 "$XDG_RUNTIME_DIR"`, potem `dbus-run-session startplasma-wayland` — i bywa niestabilne. Jeśli i tak chcesz Waylanda dla gestów touchpada, potrzebujesz: `seatd` (running, user w `video`) + `XDG_RUNTIME_DIR` przy logowaniu, które na FreeBSD daje **`pam_xdg`** wpięty do **`/usr/local/etc/pam.d/sddm`** (porty trzymają politykę PAM w `/usr/local/etc/pam.d/`, NIE w `/etc/pam.d/`: `echo 'session optional pam_xdg.so' >> /usr/local/etc/pam.d/sddm`). Pragmatyczna alternatywa: **zostań na X11** i gesty 3-palcowe zrób przez `libinput-gestures` mapujące swipe na `qdbus` zmianę pulpitu.

> **Pulpitu nie ma dziś w gałęzi pakietów?** To się zdarza: 02.01.2027 w `latest` nie było `kde` ani `gnome`, a w `quarterly` nie było `lxqt`. Kreator pyta repozytorium po wyborze gałęzi i mówi, która go ma; `--install` sprawdza to samo przed skasowaniem dysku.

> **Klawiatura ekranu logowania** jest taka jak konsoli dla map z listy kreatora; dla mapy wpisanej ręcznie zostaje amerykańska, a przepis jest w `/root/POST-INSTALL-NOTES.txt` (`/usr/local/etc/X11/xorg.conf.d/00-keyboard.conf`, dla SDDM także `sddm_xkb_layout` w `rc.conf`). Kompozytory Wayland mają własne ustawienie układu. **Bez sterownika grafiki** (GPU „none” albo nierozpoznane) X11 rysuje w buforze UEFI przez `20-scfb.conf`; usuń ten plik, gdy sterownik zacznie działać.

> **COSMIC** (System76) jeszcze **NIE** w menu: w portach jest tylko `cosmic-comp` (sam kompozytor), brak `cosmic-session`/panelu/greetera → nie daje używalnej sesji. Dodanie zaplanowane, gdy pełna sesja trafi do binarnego pkg (TODO w `docs/DESIGN.md` §4).
>
> **Gershwin** (desktop GNUstep w stylu macOS, rozwijany w GhostBSD) też **NIE** w menu — i to świadomie. To wczesna **alfa**; na czystym FreeBSD stawia się go tylko przez `gershwin-build` (build ze źródeł) lub z **niestabilnych repo GhostBSD**, brak czystego binarnego `pkg` z gotową sesją (dziś używa nawet `xfce4-wm` jako WM). Ta sama logika co przy COSMIC: dodanie będzie jednolinijkowe (jak Mango), gdy trafi do binarnego pkg jako samodzielna sesja. Na razie wybierz **`none`** i złóż Gershwina ręcznie po instalacji.

## Faza laptop (automatyczna, gdy wykryta bateria)

Gdy `hw.acpi.battery.units > 0`, po quirkach urządzeń odpala się dedykowana faza konfigurująca system pod laptopa:

- **Zarządzanie energią:** `powerd_enable=YES` (adaptive na baterii, hiadaptive na AC) + `performance_cx_lowest=C2` / `economy_cx_lowest=Cmax`.
- **Suspend / klapa:** jeśli firmware wspiera **S3** (`hw.acpi.supported_sleep_state`) i instalujesz desktop → `hw.acpi.lid_switch_state=S3` (zamknięcie klapy usypia) + `devfs.conf` daje grupie `operator` dostęp do `/dev/acpi`, żeby power-menu robiło `acpiconf -s 3` bez roota. **Brak S3 = głośna notka** — nowe laptopy (s0ix-only) nie mają suspendu na FreeBSD (s2idle nie ma także w 15.2); na ThinkPadach sprawdź w BIOS `Sleep State = "Linux"`. Przy `DESKTOP_TYPE=none` (laptop-serwer) klapa NIE usypia.
- **Touchpad:** `kld_list+="ig4 iichid"` (HID-over-I2C — warunek pełnego multitoucha/gestów) + `hw.psm.synaptics_support=1` dla touchpadów PS/2.
- **Backlight:** reguła devfs dająca grupie `video` dostęp do `/dev/backlight/*` — klawisze jasności działają z sesji usera (`backlight(8)`).
- **ThinkPad:** wykrycie po SMBIOS → `kld_list+=acpi_ibm` (hotkeys, wentylator, LED).

## Uwagi per-urządzenie

Te dwa urządzenia są powodem, dla którego instalator ma taki kształt. Werdykty z [`docs/DESIGN.md`](docs/DESIGN.md) §5 (badanie sprzętowe 10 agentów, czerwiec 2026).

### GPD Pocket 4 (Ryzen 8840U / Radeon 780M)

> **WiFi/Bluetooth — WERDYKT NAJPIERW: NIE DZIAŁA (severity: BLOCKER).** Chip to AMD RZ616 = MediaTek **MT7922** (Filogic 330P, PCI `14c3:0616`) — **nie** Intel AX210. Sterownik `mt76` jest in-tree od 14.x, ale **odłączony od builda**, a raporty z forum (styczeń 2026) pokazują **zero udanych asocjacji**. Bluetooth to osobny interfejs USB, też martwy. **Musisz bootstrapować przez wired/USB-Ethernet** (przejściówka USB-C `ure`/`cdce`, USB-tether telefonu, albo stick USB WiFi `rtwn`/`run`). Instalator ustawia `WIFI_SUPPORTED=0` i ostrzega.

| Komponent | Status | Severity |
|---|---|---|
| WiFi/BT (MT7922) | **NIE DZIAŁA** — brak asocjacji | **BLOCKER** |
| Radeon 780M GPU | **DZIAŁA** — `drm-61-kmod` + `amdgpu` + **sześć** flavorów firmware AMD Phoenix; zły/brakujący flavor = **KERNEL PANIC** | medium |
| 780M Vulkan compute | hard-lock GPU przy długim compute (drm-kmod #387) | medium |
| Rotacja konsoli / loadera | **NIEMOŻLIWA** — `kern.vt.rotate` nie istnieje; TUI bsdinstall wyświetla się **bokiem** na portretowym panelu | high (UX) |
| Rotacja GUI | **DZIAŁA po loginie** — Wayland `output eDP-1 transform 90/270`, Plasma Portrait, Xorg `xrandr --rotate right` | — |
| Audio (ALC287) | możliwe z `snd_hda`; wartości pinów per-unit (`dev.hdaa.N.pindump=1` → `/boot/device.hints`); brak Auto-Mute | medium |
| Auto-rotate akcelerometr (MXC6655) | **NIE** — brak IIO / iio-sensor-proxy | low |
| Sterowanie wentylatorem | **NIE** — brak odpowiednika `gpd-fan`; EC działa autonomicznie | low |

ARC ZFS jest capowany na modelu 12 GB RAM: `vfs.zfs.arc_max="4294967296"` (4 GiB, **w bajtach** — forma `"4G"` bywa odrzucana). Swap domyślnie **8 GiB, szyfrowany**.

780M działa, ale powiązanie z flavorami firmware jest kruche: sześć split-pakietów — `gpu-firmware-amd-kmod-{dcn-3-1-4, gc-11-0-1, gc-11-0-4, psp-13-0-4, sdma-6-0-1, vcn-4-0-2}` — musi być obecnych, a `amdgpu` ładuje się przez **`sysrc kld_list+=amdgpu`**, *nigdy* przez `loader.conf` (to panikuje wczesny boot). Na niektórych buildach 14.3 `amdgpu` w `kld_list` zamrażał boot, więc istnieje fallback `kldload amdgpu` po boocie.

### Microsoft Surface (best-effort)

> **Werdykt WiFi (zależny od chipu):** AX200/AX201 (Go 2/3, Pro 7/8) działają przez `iwlwifi` — **802.11 a/b/g/n/ac od 14.3 (LinuxKPI)**, ax/Wi-Fi 6 w toku (FreeBSD Foundation, 2026); QCA6174 (oryginalny Go, wiele Pro 4–6) ma `ath10k` odłączony → **brak WiFi, użyj donglea USB**.

| Komponent | Status | Severity |
|---|---|---|
| Klawiatura/touchpad (Laptop 1–6, Book 3, Laptop Studio) | **MARTWE** — routowane przez Surface Aggregator Module (SAM), brak sterownika. **Wymaga zewn. USB kbd + mysz nawet do instalacji** | **BLOCKER** (te modele) |
| Type Cover (Pro / Go) | **DZIAŁA** — USB-HID przez `ukbd`/`hkbd`/`hms`/`hmt` (nie SAM) | — |
| Touch / pen (Pro 4+, Book, Laptop, Studio) | **NIE** — IPTS wymaga linuksowego `iptsd` | medium |
| Touch (Go / Go2 / Go3) | może przez `iichid`/`ig4`/`hmt` — **niska pewność** | low-conf |
| GPU | Intel `i915kms` / AMD `amdgpu` — działa | — |
| Bluetooth, kamery, sensory, **suspend S3** (S0ix) | **NIE** | medium |
| ARM64 Snapdragon (Pro 11. gen / Laptop 7. gen) | **poza zakresem** — wykryty i **odrzucony** | — |

Surface HID-over-I2C potrzebuje `sysrc kld_list+="ig4 iichid"` i `loader.conf hw.usb.usbhid.enable=1`; AX200/AX201 potrzebują `sysrc kld_list+=if_iwlwifi wlans_iwlwifi0=wlan0`.

## Pętla testu na żywo

Instalator rozwijany jest na realnym sprzęcie bootowanym z live memstick. Pętla (szczegóły w [`docs/LIVE-TEST.md`](docs/LIVE-TEST.md)):

1. **Boot** targetu z live media i bootstrap jak wyżej (`git clone … && bash install.sh`).
2. **Fix na `main`** (na maszynie dev), push.
3. Na targecie **`git pull`** w sklonowanym repo i **re-run** — bez przenagrywania pendrive'a.
4. Po zerwanym SSH najpierw `tmux attach`: instalator mógł działać dalej, a `--resume` obok niego odmówi. Przy przerwanej instalacji (panic, zerwane SSH, zasilanie) **`bash install.sh --resume`** szuka jej na dyskach (pule ZFS i partycje UFS, tylko do odczytu) i wznawia od ostatniej ukończonej fazy, także po restarcie. Nigdy nie partycjonuje: gdy nie ma czego wznawiać, mówi dlaczego i kończy. Zaszyfrowaną partycję (GELI) najpierw otwórz: `geli attach <partycja>`. Po odciętym prądzie ustawienia i lista pakietów wracają do stanu po ostatniej ukończonej fazie; po zwykłym przerwaniu (Ctrl+C, błąd) zostają, razem z tym, co poprawisz ręcznie.
   Na systemie zainstalowanym przed 31.12.2026 usuń `/var/db/freebsd-installer`: tamte wersje zostawiały w nim plik ustawień z hashami haseł.

Pomoce przy teście:

- **Log:** **`/tmp/freebsd-installer.log`**, a dziennik poprzedniego uruchomienia zostaje w `/tmp/freebsd-installer.log.old`. Z drugiej konsoli: `tail -f /tmp/freebsd-installer.log`.
- **Wiele TTY:** vt(4) daje `Alt+F1`…`Alt+F8`. Instalator na jednym, debug na drugim (`top`, `tail -f`, ręczny `pkg`).
- **SSH:** ustaw hasło roota (`passwd`), `service sshd onestart`, potem steruj instalacją zdalnie. Odpalaj w `tmux`, żeby zerwana sesja SSH nie ubiła instalacji.
- **Menu recovery:** każda komenda owinięta w `try()`, która padnie, otwiera menu **Retry / Shell / Continue / Log / Abort**. Po obejrzeniu dziennika i po wyjściu z shella wracasz do menu, a komenda rusza ponownie dopiero po **Retry** (przy `bsdinstall` to znaczy: dysk jest kasowany jeszcze raz). **Continue** nie ma przy krokach, bez których system nie powstanie. Pominięte kroki wymienia ostatnie okno i `/root/POST-INSTALL-NOTES.txt`.

## Boot environments ZFS (rollback jako feature)

Na profilu **ZFS** system dostaje boot environments `bectl`, a instalator eksponuje to na wierzchu. Boot environment to natychmiastowy (<1 s) snapshot+clone datasetu root, który możesz bootować niezależnie z menu loadera:

```sh
bectl create pre-upgrade-$(date +%F)      # natychmiastowy snapshot+clone
bectl activate -t pre-upgrade-2026-06-15  # zbootuj STARY BE raz (tymczasowo)
bectl activate pre-upgrade-2026-06-15     # ustaw jako trwały domyślny
```

`freebsd-update` i `pkg` automatycznie tworzą BE przed zmianą systemu, więc zły upgrade to **reboot-i-wybierz-poprzedni-BE** — bez przywracania z backupu. To najmocniejszy argument za ZFS zamiast UFS. **UFS nie ma `bectl`** — wybór profilu UFS wymienia boot environments na niższy narzut.

## Znane ograniczenia / jeszcze niewspierane

- **Dual-boot.** v0.1 robi **tylko whole-disk auto layout** i kasuje wszystko, co jest na wybranym dysku. Plik ustawień z `PARTITION_SCHEME` innym niż `auto` jest odrzucany.
- **Resume bez zapisanych ustawień.** `--resume` po restarcie działa od pierwszego zamontowania nowego systemu; ustawień, których nie zdążył zapisać, nie odtwarza z plików systemu (freebsd#2). Przerwany sam `bsdinstall` zaczyna się od nowa przez `--install`.
- **Secure Boot.** Nieobsługiwany. Historia Secure Boot FreeBSD różni się od linuksowego MOK/shim; na razie wyłącz Secure Boot w firmware.
- **Szyfrowanie dysku (GELI)** jest opcją dla ZFS i dla UFS, eksperymentalną na kapryśnym UEFI (GPD/Surface): sprawdź odblokowanie przy starcie, zanim na nim polegniesz. Utraconego hasła nie da się odzyskać. O hasło pyta instalator, zanim ruszy dysk, także z `--non-interactive`; przyjmuje tylko znaki, które ma program ładujący. Przy starcie pyta program ładujący, z klawiaturą amerykańską. Wymiana obok zaszyfrowanego systemu jest zawsze szyfrowana. Partycja EFI zostaje jawna.

## Uruchamianie testów

Testy są samodzielne — bez roota, bez prawdziwego sprzętu. Lecą pod `DRY_RUN=1` i eksportują guard instalatora, żeby moduły `lib/*.sh` dały się source'ować.

```sh
bash tests/test_config.sh        # round-trip zapisu/odczytu configu
bash tests/test_hardware.sh      # detekcja sprzętu / mapowanie GPU + firmware
bash tests/test_checkpoint.sh    # checkpoint set/reached/migrate
bash tests/test_resume.sh        # --resume po restarcie
bash tests/test_validate.sh      # validate_config() — bramka bezpieczeństwa pre-install
bash tests/test_refusal.sh       # kiedy instalator odmawia, zanim dotknie dysku
bash tests/test_own_names.sh     # etykiety partycji, których nie ma żaden inny dysk
bash tests/test_rest.sh          # sieć, próba na sucho, znaczniki faz, hooki, co zostaje w nowym systemie
bash tests/test_accounts.sh      # hasła, konta, sudo, powłoka, presety
bash tests/test_interrupted.sh   # menu błędu, drugi instalator, dziennik, powrót w tej samej sesji
bash tests/test_bsdinstall.sh    # generacja pliku bsdinstall (preamble + setup script)
bash tests/shellcheck.sh         # analiza statyczna / lint (potrzebny shellcheck)
```

`tests/shellcheck.sh` lintuje każdy plik `.sh` i jest najszybszym sposobem na złapanie pułapek `set -Eeuo pipefail`, na które ten kod uważa (np. `(( x++ ))` zwracające 1 przy zerze, `grep` w `$()` wywalający pipeline).

## Układ projektu

```
install.sh        — entry point: parsowanie argów, orkiestracja wizarda, dispatch faz
configure.sh      — wrapper: exec install.sh --configure

lib/              — moduły biblioteczne (SOURCE'owane, nigdy uruchamiane)
  constants.sh    — CONFIG_VARS[], CHECKPOINTS[], ścieżki, stałe ZFS/AMD-firmware/disk-probe
  protection.sh   — guard: odmawia uruchomienia, jeśli nie source'owany przez instalator
  logging.sh      — einfo/ewarn/eerror/elog + logowanie do /tmp/freebsd-installer.log
  utils.sh        — try() recovery, checkpointy, is_efi/has_network, generate_password_hash
  dialog.sh       — prymitywy gum/dialog + run_wizard
  config.sh       — config_save/load + validate_config()
  hardware.sh     — detekcja CPU/GPU/dysk/WiFi/Surface/GPD przez pciconf/sysctl/kenv
  bsdinstall.sh   — generacja + uruchomienie pliku scripted-install bsdinstall
  chroot.sh       — chroot_exec/chroot_sh/chroot_pkg/chroot_teardown (świadome DRY_RUN)
  gpu.sh          — drm-kmod + flavory firmware + kld_list
  desktop.sh      — DE / display manager / seatd+dbus / grupy
  system.sh       — locale (login.conf + cap_mkdb), users, finalize, baseline bectl
  laptop.sh       — faza laptop: powerd, lid/S3, devfs (backlight+acpi), ig4/iichid, acpi_ibm
  umpc.sh         — quirki GPD Pocket 4 / Surface
  hooks.sh        — haki faz before_*/after_*
  preset.sh       — export/import reużywalnego configu (nakładka sprzętowa)

tui/              — ekrany TUI (każdy to screen_*() zwracający TUI_NEXT/BACK/ABORT)
data/             — bundlowana binarka gum, motyw dialog
presets/          — przykładowe konfiguracje
hooks/            — *.sh.example
tests/            — samodzielne testy + live-hw-check.sh (POSIX sh — diagnostyka na live USB)
docs/DESIGN.md    — spec implementacyjny (szablony bsdinstall, matryca sprzętowa, caveaty)
docs/LIVE-TEST.md — runbook testu na żywym sprzęcie (pętla fix→pull→re-run)
docs/LIVE-USB-CHECKLIST.md — checklist sprzętowy przed instalacją, per maszyna-kandydat
docs/DAILY-DRIVER-AUDIT.md — audyt: co działa na FreeBSD jako desktop daily driver (2026-07)
docs/HANDOFF.md   — status / co podłączone vs TODO
```
