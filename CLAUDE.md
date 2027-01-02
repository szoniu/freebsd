# CLAUDE.md — Project context for Claude Code (FreeBSD installer)

## What this is

Interactive TUI installer for **FreeBSD 14.x/15.x (tried on 15.1 and 15.2)** written in Bash + `gum`. A faithful
port of a family of 6 sibling Linux installers (Void / Gentoo / …) to FreeBSD. Goal:
bootstrap `bash`/`gum` on the live memstick via `pkg`, clone the repo, run `./install.sh`,
and be guided from disk selection to a working desktop. `./install.sh --resume` recovers
an interrupted install.

Two things make FreeBSD fundamentally different from the Linux siblings:

1. **The base install is driven by `bsdinstall(8)` in scripted mode.** We do not partition,
   extract a rootfs, or install a bootloader ourselves — we **generate a bsdinstall script**
   (preamble + chrooted setup script) and let `bsdinstall script FILE` do the destructive
   base install (GPT, base.txz/kernel.txz, loader, root/user accounts, base sysrc).
2. **Single-process model — NO chroot re-invocation.** Unlike Void/Gentoo (which copy the
   installer into the target and re-`exec` themselves inside the chroot), our post-install
   phases (gpu / desktop / quirks / extras / finalize) run in the **OUTER process** and shell
   into the mounted target via `chroot_exec`/`chroot_sh`/`chroot_pkg`. `pkg`/`sysrc`/`pw` all
   exist in the freshly installed base, so a plain `chroot` is enough — there is no second
   "inner process" and no `__chroot_phase` argument.

The spec / research brief is **`docs/DESIGN.md`** (10-agent research workflow output). Read it
for bsdinstall templates, the hardware cheat-sheet, the graphics/desktop matrices, the device
caveats (GPD Pocket 4, Surface), and the live-media bootstrap sequence. `docs/HANDOFF.md`
tracks implementation status.

## Architecture

### Single-process flow (`install.sh main`)

```
full:      run_configuration_wizard → screen_progress → run_post_install
configure: run_configuration_wizard
install:   config_load → screen_progress → run_post_install
resume:    resume_interrupted → screen_progress → run_post_install
```

`screen_progress()` (`tui/progress.sh`) runs the checkpointed phases in order via `_run_phase`:
`preflight → bsdinstall → mount_target → gpu → desktop → device_quirks → laptop → extras → finalize`.
`bsdinstall` is the single destructive phase; `mount_target` re-imports/re-mounts the target
so the OUTER-process chroot phases can run.

### File structure

```
install.sh              — Entry point, arg parsing, source order, phase orchestration (main)

lib/                    — Library modules (SOURCED, never executed)
├── protection.sh       — Guard: aborts unless $_FREEBSD_INSTALLER is set
├── constants.sh        — Paths, sizes, GPT type aliases, ZFS/DRM/AMD-firmware/DISK_PROBE
│                         constants, TUI exit codes, CHECKPOINTS[], CONFIG_VARS[]
├── logging.sh          — _log + elog/einfo/ewarn/eerror/die, colors, file + stderr
├── utils.sh            — try() (recovery menu, text fallback w/o dialog, LIVE_OUTPUT via tee),
│                         checkpoint_set/reached/clear/migrate_to_target,
│                         is_root/is_efi(machdep.bootmethod)/is_supported_arch(amd64-only)/
│                         has_network/ensure_dns(ping -t), check_dependencies,
│                         generate_password_hash (openssl passwd -6),
│                         countdown, bytes_to_human
├── resume.sh           — --resume: progress kept on the target, find_interrupted (ZFS/UFS, read-only),
│                         resume_interrupted
├── dialog.sh           — TUI wrapper (gum/dialog/whiptail; NOT bsddialog); primitives
│                         (msgbox/yesno/menu/radiolist/checklist/inputbox/passwordbox/
│                         infobox/textbox/gauge); register_wizard_screens + run_wizard;
│                         bundled gum extraction; dialogrc theme
├── config.sh           — config_save/load/dump/diff (${VAR@Q} quoting, new 0600 file),
│                         validate_config() pre-install safety gate
├── hardware.sh         — detect_all_hardware: CPU (sysctl hw.model/ncpu/physmem-BYTES),
│                         GPU (pciconf -lv, BOTH vendor=/device= and chip= formats; hybrid),
│                         WiFi (class 0x0280; WIFI_SUPPORTED gate), disks (kern.disks +
│                         geom + gpart show -p, boot medium excluded), ESP/Windows detect,
│                         DEVICE_PROFILE via kenv SMBIOS (Surface / GPD Pocket 4),
│                         get_hardware_summary, get_disk_list_for_dialog,
│                         serialize/deserialize_detected_oses, _gpu_driver_for
├── bsdinstall.sh       — bsdinstall_generate_script (preamble: ZFS/UFS; + chrooted setup
│                         script), bsdinstall_wipe_target (export pool/destroy/labelclear),
│                         bsdinstall_run, bsdinstall_mount_target, _mib_to_size,
│                         _resolve_part_by_type
├── chroot.sh           — chroot_exec / chroot_sh / chroot_pkg / chroot_teardown (all DRY_RUN-aware)
│                         + chroot_loader_conf_set (dotted loader.conf knobs — sysrc refuses dots)
│                         + chroot_devfs_rule_add (shared [localrules=10] devfs ruleset)
├── gpu.sh              — gpu_install: drm-kmod + AMD Phoenix firmware flavors + kld_list +
│                         video group (OUTER process, via chroot_*)
├── desktop.sh          — desktop_install: X11/Wayland prereqs, DE pkg, display manager,
│                         seatd/dbus, seatd_group=video; install_extras (gaming)
├── system.sh           — system_finalize: cap_mkdb re-assert, bectl baseline, efibootmgr
│                         re-pin, POST-INSTALL notes, pkg cache reclaim (the "finalize" phase)
├── umpc.sh             — device_quirks_apply: dispatch on DEVICE_PROFILE (generic /
│                         gpd_pocket4 / surface), best-effort FreeBSD workarounds + notes
├── laptop.sh           — laptop_setup_apply ("laptop" phase): gated on BATTERY_DETECTED,
│                         powerd + Cx states, suspend (S3-only, probed on the LIVE system),
│                         backlight devfs.rules (group video), I2C touchpad (ig4+iichid +
│                         psm synaptics hint), ThinkPad acpi_ibm; reuses _gpu_kld_list_append
│                         and umpc.sh's _quirk_note_* helpers
├── hooks.sh            — maybe_exec 'before_<cp>' / 'after_<cp>', and before_install / after_install around all
└── preset.sh           — preset_export/import (PRESET_HW_VARS stripped → re-detected)

tui/                    — TUI screens (screen_*; each returns TUI_NEXT/BACK/ABORT)
├── welcome.sh          — screen_welcome: branding + destructive notice + prereq gate
│                         (arch/root/network); amd64-only, aborts on aarch64
├── preset_load.sh      — screen_preset_load: skip / file / browse
├── hw_detect.sh        — screen_hw_detect: detect_all_hardware + summary (informational)
├── disk_select.sh      — screen_disk_select: whole-disk auto only (v0.1); bare device name
├── filesystem_select.sh — screen_filesystem_select: ZFS (bectl) | UFS + optional GELI root
├── swap_config.sh      — screen_swap_config: dedicated freebsd-swap partition | none
│                         (NO zram, NO swapfile-on-ZFS) + optional swap encryption
├── network_config.sh   — screen_network_config: hostname (RFC 1123)
├── locale_config.sh    — screen_locale_config: timezone (tzsetup) + locale (login.conf
│                         class) + console keymap (vt)
├── gpu_config.sh       — screen_gpu_config: show detected GPU, override vendor
├── desktop_select.sh   — screen_desktop_select: DESKTOP_TYPE + derived DISPLAY_MANAGER
├── pkg_branch_config.sh — screen_pkg_branch_config: PKG_BRANCH quarterly|latest; default
│                         follows DESKTOP_TYPE (none → quarterly, any DE → latest)
├── user_config.sh      — screen_user_config: root pw, user, groups (wheel,operator,video),
│                         doas/sudo
├── extra_packages.sh   — screen_extra_packages: extra pkg + gaming
├── preset_save.sh      — screen_preset_save: optional export (hw values stripped)
├── summary.sh          — screen_summary: validate_config + full summary + typed YES + countdown
└── progress.sh         — screen_progress: within-session resume + checkpointed phases (live output)

data/                   — Static assets
├── dialogrc            — Dark TUI theme (loaded via DIALOGRC)
└── gum.tar.gz          — Bundled gum v0.17.0 (FreeBSD/amd64 static binary)

docs/                   — DESIGN.md (the research brief / spec) + HANDOFF.md (status) +
                          LIVE-TEST.md (field runbook) + LIVE-USB-CHECKLIST.md (per-machine
                          live checklist) + DAILY-DRIVER-AUDIT.md (laptop candidate verdicts)
presets/                — example.conf
tests/                  — Standalone tests (test_config / test_hardware / test_checkpoint /
                          test_validate / test_bsdinstall / test_config_values / test_teardown / test_resume / test_pool_name / test_ufs_geli / test_loader_conf / test_devfs_rules /
                          test_pkg_branch;
                          shellcheck.sh); live-hw-check.sh
                          (POSIX sh — runs on the bare live medium, do NOT introduce bashisms)
hooks/                  — before_install.sh.example / after_install.sh.example
```

> Note: there is no `data/mirrors.sh`/`data/gpu_database.sh` (Void-only — pkg has no mirror
> picker and the GPU matrix lives inline in `lib/gpu.sh` / `docs/DESIGN.md`), no `kernel.sh`
> / `bootloader.sh` / `secureboot.sh` / `rootfs.sh` / `xbps.sh` (all subsumed by bsdinstall),
> and no `kernel_select` / `secureboot_config` / `desktop_config` screens.

### TUI screen conventions

Each screen is a `screen_*()` returning `TUI_NEXT`(0) / `TUI_BACK`(1) / `TUI_ABORT`(2).
`run_wizard()` in `lib/dialog.sh` advances/retreats the screen index by the return code; a
dialog **Cancel is treated as `TUI_BACK`**. Screens set `CONFIG_VARS` and `export` them.

`dialog_*` arity (getting this wrong makes the wizard "bounce back"):
- `dialog_menu "TITLE" tag desc tag desc …` — PAIRS, no prompt arg (the title carries meaning)
- `dialog_radiolist/dialog_checklist "TITLE" tag desc state tag desc state …` — TRIPLES
- `dialog_inputbox "TITLE" "TEXT" "default"` (3 args), `dialog_passwordbox "TITLE" "TEXT"` (2 args)
- `dialog_yesno "TITLE" "TEXT"`, `dialog_msgbox "TITLE" "TEXT"`, `dialog_infobox "TITLE" "TEXT"`,
  `dialog_textbox "TITLE" "FILE"`

### Configuration variables

All config vars live in `CONFIG_VARS[]` in `lib/constants.sh` (read it for the authoritative
list + inline value docs). Highlights vs the Linux siblings:

| Variable | Values | Note |
|---|---|---|
| `TARGET_DISK` | nda0/nvd0/ada0/da0/vtbd0 | bare name (NVMe-first probe; boot medium excluded) |
| `FS_PROFILE` | zfs / ufs | ZFS gets bectl; UFS does not |
| `BOOT_TYPE` | UEFI / BIOS / BIOS+UEFI / auto | auto = `machdep.bootmethod` |
| `GELI_ROOT` | 0 / 1 | full-disk geli root (test on quirky UEFI first) |
| `SWAP_TYPE` | partition / none | NO zram; NO swapfile-on-ZFS |
| `SWAP_ENCRYPTION` | 0 / 1 | → `swapN.eli` (one-time key; breaks hibernate) |
| `ARC_MAX_BYTES` | integer **BYTES** | `vfs.zfs.arc_max` — emit BYTES, never "4G" |
| `LOCALE` / `LOCALE_CLASS` | en_US.UTF-8 / english | locale is a `login.conf` class, not a file |
| `ROOT_PASSWORD_HASH` / `USER_PASSWORD_HASH` | `$6$…` | SHA-512 (`openssl passwd -6`); never plaintext, never `$y$` yescrypt |
| `USER_GROUPS` | wheel,operator,video | FreeBSD convention |
| `PRIV_TOOL` | doas / sudo | doas writes `/usr/local/etc/doas.conf` |
| `PKG_BRANCH` | quarterly / latest | written to `/usr/local/etc/pkg/repos/FreeBSD.conf` BEFORE `pkg bootstrap`; switches BOTH `FreeBSD-ports` and `FreeBSD-ports-kmods` (kmods get `priority: 10`). Enum-checked in `validate_config` — the value lands inside a root-executed heredoc |
| `GPU_KMOD` | amdgpu / i915kms / nvidia-modeset | loaded via `kld_list`, never loader.conf |
| `DRM_PKG` | drm-kmod / drm-61-kmod / drm-66-kmod / drm-612-kmod | metaport matches running kernel |
| `GPU_FW_FLAVORS` | space-separated | AMD Phoenix needs all six or it panics |
| `DEVICE_PROFILE` | generic / gpd_pocket4 / surface | from kenv SMBIOS |
| `WIFI_SUPPORTED` | 0 / 1 | 0 (e.g. MT7922) → warn, require wired bootstrap |
| `BATTERY_DETECTED` | 0 / N | ACPI battery count (`hw.acpi.battery.units`) — gates the `laptop` phase |
| `DESKTOP_TYPE` | none/kde/gnome/xfce/mate/cinnamon/lxqt/sway/niri/hyprland/mango | mango = dwl-based Wayland tiling (tty+seatd) |
| `DISPLAY_MANAGER` | ly/sddm/gdm/lightdm/none | derived from DESKTOP_TYPE (kde → ly: SDDM cannot start a Wayland session) |
| `ENABLE_GAMING` | yes/no | Steam/wine/gamescope where available |

### bsdinstall script generation (`lib/bsdinstall.sh`)

`bsdinstall_generate_script()` renders `${BSDINSTALL_SCRIPT}` from CONFIG_VARS as two parts:

1. **PREAMBLE** (sh variable assignments, no shebang): `DISTRIBUTIONS="kernel.txz base.txz"`,
   `nonInteractive=YES`, then either `_emit_zfs_preamble` (`ZFSBOOT_DISKS`, `ZFSBOOT_VDEV_TYPE`,
   `ZFSBOOT_POOL_NAME`, `ZFSBOOT_CONFIRM_LAYOUT=0`, `ZFSBOOT_FORCE_4K_SECTORS=1`,
   `ZFSBOOT_POOL_CREATE_OPTIONS` **set explicitly**, optional `ZFSBOOT_BOOT_TYPE`/`SWAP_*`/
   `GELI_*`) or `_emit_ufs_preamble` (a single `PARTITIONS="DISK GPT { …M efi, …g freebsd-swap,
   auto freebsd-ufs / }"` line).
2. **SETUP SCRIPT** (after `#!/bin/sh`, runs LAST, chrooted in `/mnt`): `_emit_setup_script` —
   hostname/hosts, base sysrc, `tzsetup`, keymap, locale `login.conf` class + `cap_mkdb`, the
   user account (`pw useradd` + hash via stdin), `pkg bootstrap`/`pkg install bash git doas`,
   and boot-critical loader.conf (`zfs_load`, `vfs.zfs.arc_max`). The heredoc is expanded on
   the HOST so CONFIG_VARS interpolate into the file; `%q` is used for hashes/usernames.

The file is `chmod 600` (contains hashes). `bsdinstall_run()` = generate + wipe + `try
"…" bsdinstall script FILE`.

### Re-mount + chroot post-install phases

`bsdinstall` unmounts on completion. `bsdinstall_mount_target()` brings the target back up:
ZFS → `zpool import -fR ${MOUNTPOINT}` + `zfs mount -a`; UFS → mount the freebsd-ufs root +
ESP via `_resolve_part_by_type`. It also mounts `devfs` and copies `resolv.conf` so chrooted
`pkg` works. The `gpu`/`desktop`/`device_quirks`/`extras`/`finalize` modules then run in the
OUTER process and touch the target ONLY through `chroot_exec`/`chroot_sh`/`chroot_pkg` (all
DRY_RUN-aware). `chroot_teardown` (EXIT trap + end of `run_post_install`) unmounts devfs/ESP
and exports the pool.

### Checkpoints / resume

`checkpoint_set "name" [meta]` writes a file in `${CHECKPOINT_DIR}`; `checkpoint_reached`
tests it; `_run_phase` skips a phase whose checkpoint exists. After `mount_target`,
`checkpoint_migrate_to_target` moves checkpoints onto the target so a reformat clears them.

- **Progress lives on the target** from the first mount on (`save_progress_on_target`, `lib/resume.sh`): the settings (0600,
  fixed name, whatever `--config` was called) and the checkpoints, in `/var/db/freebsd-installer`. Not under its `/tmp`,
  which is a dataset of its own. `forget_progress_on_target` removes both at the end, so a finished system has no copy of
  the hashes and nothing that `--resume` would take for an interrupted installation.
- **`--resume` never partitions** (`_KEEP_DISK`, and `_phase_bsdinstall` dies under it). `resume_interrupted` looks into
  every pool (imported read-only, by its number, under a name of its own: two disks can both have a `zroot`) and every
  UFS partition, works on a private copy of what it finds, and mounts the target again whatever the checkpoints say.
  The disk is the one it was found on, not the name in the settings: names change with the disks connected.
- **A phase is on the disk before it is marked as done** (`make_it_last`): `zpool sync`, and on UFS read-only and back,
  because `sync` there saves nothing for up to half a minute (measured on a raw disk: 0 of 40 files after `sync` and
  5 s, 40 of 40 this way). With a file open for writing read-only is refused; then `fsync` on every file and directory.
- **Every mark comes with `state-<checksum>.tar`** (`save_state`: `/etc`, `/usr/local/etc`, `loader.conf`, the package
  database), and `--resume` goes back to it: the phase that was cut off installs its packages anew. Without it, cut off in
  a long phase: on UFS `pkg` said "database disk image is malformed", on ZFS the installation was completed with 256
  files damaged, because the database is written at once and the files seconds later. Files in `etc` that came later are
  deleted first (`pkg` keeps an empty one), `resolv.conf` is that of today. After a trial count `pkg check -sa`, a system
  that starts proves nothing.
- **The order in `save_state` is the point of it**: packages on the disk, the copy that tells of them, the older copy gone,
  then the mark, each step flushed before the next. A copy made before its packages were written brought back a database
  in which they were installed, and `pkg install` left the empty files as they were.
- **A system started in the meantime** is recognised by `/entropy`, which FreeBSD writes anew at every start (a date would
  not do, the clock of the medium can be hours off). Its settings go back all the same, so they are packed into
  `/root/before-resume-<date>.tar` first, and the question says so.
- **It goes back only after a power cut or a kill.** The exit trap writes everything to the disk and leaves `stopped`
  (`note_clean_stop`); then a repair made by hand in the new system stays. Only a process that has written the state itself
  may say so (`_WHOLE`): a `--resume` stopped before it went back would call the damage of the run before it whole.
- **`--resume` next to an installation that still runs** (a lost SSH session does not end it) stops: `fstat -f`, and
  `INSTALLER_PID_FILE` for one that waits at a question and has nothing open there.
- **Encrypted UFS is ours, bsdinstall has no words for it** (`ufs_encrypted_part` in `_emit_partition_step`). It reads the
  first part of the script into its own shell and calls each step by name, so a function `bsdinstall` in there takes over
  the steps that make partitions and passes everything else on. `geli init -g`: `/boot` is on the encrypted partition, the
  loader asks for the passphrase and hands the key to the kernel. Until 31.12.2026 the wizard asked for it, the summary
  promised it and the disk was in the clear; so was `SWAP_ENCRYPTION` with UFS. Swap next to an encrypted root is always
  encrypted, with ZFS as well.
- **A name of a pool says nothing about whose it is.** `free_pool_name` takes `zroot2` when another disk has a `zroot`
  (bsdinstall stops at a question otherwise), after the disk is erased: the other half of a mirror keeps the name. Before
  that only the pools with a device on it are exported: by name it would take one from another disk by force. The disk, the name and the number of the
  pool are noted in `base-system` next to the checkpoints.
- **A pool is imported by its number, read from the label on `TARGET_DISK`** (`zdb -l`), also without `--resume`: another
  disk can have a `zroot`, and that there is only one of them does not say whose it is.
- **There is no link in our directory**; `has_progress` refuses one anywhere in it. Root would write through it.
- **Try UFS only on a raw image or with `cache=writethrough`.** UFS never tells the disk to empty its cache, so killing
  QEMU with a plain qcow2 loses what was written long before, and that looks like a fault of the installer.
- **Nothing found ends with a message**, not with a new installation: encrypted and closed (GELI: `geli attach`
  first), several with nobody to ask. Rebuilding lost settings from an installed system is not there (freebsd#2).
- Stopped before the first mount (`bsdinstall` itself), there is nothing on the disk that says so: `--install` again. Once
  `bsdinstall` is done its mark is in `/tmp`, and `--install` offers to go on; `--resume` points there.
- **`freebsd-install-baseline` is made after `forget_progress_on_target`**: a boot environment keeps the system as it is for
  good, the settings with the hashes included.
- `screen_progress()` without `--resume` offers to go on when it finds the mark of `bsdinstall` in `/tmp`; "No" starts over,
  after `may_be_erased`. The base system keeps the settings it was made with (`_use_base_settings`, `BASE_VARS`), whatever
  was typed since: another password was in the summary and did not open the system.
- **Next to an installer that is running nothing starts** (`_other_installer`, in `screen_progress` and `--resume`): a second
  `--install` found no marks, they are on the target by then, and erased the disk under the first one.
- **`CHECKPOINT_DIR` is made before the first phase** (`own_checkpoint_dir`), 0700, and one of somebody else is refused: a
  mark that a phase is done decides what is skipped.

### `try` and logging

`try "description" cmd args…` wraps every fallible command; on failure it shows a
retry/shell/continue/log/abort menu (text fallback when `dialog` is missing, e.g. early
chroot). `must` is the same without "continue", for a step nothing after it can do without
(bsdinstall, every mount of the target). Shell and log come back to the menu: running the
command again is a choice of its own. A phase with a skipped step gets no checkpoint, and
the last window names the step. Without a terminal it stops instead of asking. The whole
`screen_progress` run sets `LIVE_OUTPUT=1`, so output streams to the terminal via `tee` and
the command's **real** exit code is read from `PIPESTATUS[0]` (tee's exit must not mask it).
Use `einfo/ewarn/eerror/elog`; `die` aborts.

## FreeBSD-specific patterns (all different from the Linux siblings)

- **`pkg`, not xbps/portage/apt.** `pkg bootstrap -f` → `pkg update -f` → `pkg install -y`.
  Non-interactive via `ASSUME_ALWAYS_YES=yes` (set by `chroot_pkg`). No mirror-picker screen.
- **`sysrc` REFUSES dotted variable names.** `sysrc -f /boot/loader.conf vfs.zfs.arc_max=…`
  dies with "name contains characters not allowed in shell" and aborts the phase — even though
  dotted knobs are exactly what `loader.conf` holds. Write those with `chroot_loader_conf_set`
  (`lib/chroot.sh`) or, inside the generated setup script, `_loader_set`; both rewrite the line
  in place so a `--resume` cannot accumulate duplicates. Undotted names (`zfs_load`) still go
  through `sysrc`. Regression guard: `tests/test_loader_conf.sh`.
- **`sysrc`/`rc.conf`, not runit/systemd.** Enable services with `sysrc foo_enable=YES`. There
  is no `/var/service` symlink dance. Use `sysrc -f /boot/loader.conf …` only for boot-critical
  knobs.
- **ZFS + `bectl`.** Root-on-ZFS is the default profile; surface boot environments prominently
  (`bectl create`/`activate`). UFS is the low-overhead alternative and has **no** bectl.
- **`drm-kmod` + AMD Phoenix firmware flavors.** `drm-kmod` is a metaport matching the running
  kernel (14.x → drm-61, 15.0 → drm-66, 15.1 and 15.2 → drm-612). The Radeon 780M (gfx1103) needs **all six**
  `${AMD_PHOENIX_FW_FLAVORS}` — a missing/wrong flavor **panics the kernel** at amdgpu load.
- **amdgpu/i915kms load via `sysrc kld_list+=…`, NEVER loader.conf.** drm-kmod in loader.conf
  panics early boot (drm-kmod #100). Always use `kld_list` in rc.conf. (On some 14.3 boxes even
  `kld_list` froze boot → fallback is `kldload amdgpu` post-boot.)
- **`/dev/input/*` needs a devfs rule or the session has no keyboard/mouse.** Defaults are
  `0600 root:wheel`, so libinput running as the user opens nothing — the compositor renders
  but is dead to input, with no error. `seatd` does NOT hand these out; the grant must come
  from `/etc/devfs.rules` (`add path 'input/*' mode 0660 group video`) + `devfs_system_ruleset`,
  written via `chroot_devfs_rule_add`. Applies to Plasma-Wayland too, not just the tiling
  compositors. `kern.evdev.rcpt_mask` already defaults to 12 on 15.1 — permissions are the
  whole problem. Regression guard: `tests/test_devfs_rules.sh`.
- **What we hand to `bsdinstall` leaves no hashes behind.** It keeps two copies of its script in `TMPDIR`, 0644 and for
  good: it gets a directory of its own (`_BSDINSTALL_TMP`), deleted afterwards, and the copy in the new system makes itself
  0700. Its log is in that directory too, so after a failure it is added to ours, through `_without_hashes`. The config
  file keeps them (0600), a preset only when somebody says so. `HUP` has a trap of its own: with the terminal gone while
  a menu waits, bash ends without the one for `EXIT`. `ROOTPASS_ENC` is not used: a script is never asked for it.
- **The passphrase of the disk is asked for by us, with ZFS as well,** and `own_zfsboot` hands it over. The window of
  `zfsboot` took letters the loader has no keys for and cut off spaces at the ends, without a word. New FreeBSD: when
  `zfsboot_takes_passphrase` says no, `zfsboot` asks by itself, and the installer says what it takes.
- **Passwords are typed with the keyboard they will be typed with later** (`use_keymap`): that of the disk with `us.kbd`,
  the only one the loader has, those of the accounts with the keymap of the new system. `kbdcontrol` ends with 0 whatever
  happens, and in tmux `/dev/tty` has no keyboard: `/dev/ttyv0` has.
- **The account starts with `/bin/sh`.** bash, git and doas/sudo come over the network, and the script in the chroot goes on
  without: `_system_account_layer` tries again at the end, and the shell changes only when bash is there. The package `sudo`
  has the line for `wheel` commented out, so `_priv_tool_rules` writes `sudoers.d/wheel`.
- **What `pw` would refuse is known before the disk is erased** (`account_problem`). The `/etc` of the medium is compared
  with, and groups with `BASE_GROUPS` as well: run from an installed FreeBSD, `/etc/group` has those of its packages.
- **`partedit` goes by what the medium was started with, not by `BOOT_TYPE`** (`ufs_plain_part` puts both right): in UEFI
  mode it writes no boot code for BIOS, in BIOS mode it leaves the ESP out of the fstab, and `bootconfig` then puts no
  loader on it. Neither disk started (tried on 02.01.2027).
- **ZFS for BIOS alone failed in the last step of `bsdinstall`**: no ESP, no mount point in the fstab, and `umount -a` with
  an empty list ends with 1. The function `bsdinstall` lets that one pass, and no other failure of it.
- **`seatd`, not elogind/systemd-logind, for Wayland.** Install `wayland seatd dbus`, `sysrc
  seatd_enable=YES dbus_enable=YES`, and **`sysrc seatd_group=video; pw groupmod video -m USER`** (commonly forgotten →
  the compositor fails silently). `elogind` and `seatd` conflict — pick seatd.
- **PipeWire is a USER service.** No `pipewire_enable` in rc.conf; it starts per-user via XDG
  autostart. Install `pipewire wireplumber pipewire-spa-oss`.
- **Locale via `login.conf` class + `cap_mkdb`, not `/etc/locale.conf`.** Append a class to
  `/etc/login.conf`, run `cap_mkdb /etc/login.conf` (the system reads the `.db`), and set the
  user's class with `pw usermod -L CLASS`.
- **Passwords: `openssl passwd -6` (SHA-512 `$6$`) + `pw … -H 0`.** Never `$y$` yescrypt (glibc-
  only, rejected by `pw -H 0`). Feed the hash via **stdin**, never argv: `printf %s "$HASH" |
  pw usermod -n USER -H 0`.
- **Swap = dedicated `freebsd-swap` partition (NO zram, NO swapfile-on-ZFS, NO zvol default).**
  Optional one-time-key encryption → `swapN.eli` (breaks hibernation). There is no zram analogue
  — do not promise it in the TUI.
- **`vfs.zfs.arc_max` in BYTES.** The "4G" form is sometimes rejected; emit a byte value
  (`finalize_config` caps `<=16 GiB` boxes at `physmem/3`).
- **MT7922 / RZ616 WiFi is unsupported (GPD Pocket 4 BLOCKER).** The `mt76` driver is in-tree but
  disconnected from the build → zero association. `WIFI_SUPPORTED=0` → warn and require wired /
  USB-Ethernet bootstrap. Surface WiFi is chip-dependent (AX200/AX201 via `iwlwifi` —
  802.11 a/b/g/n/ac since 14.3, no ax/WiFi 6 yet; QCA6174 dead).
- **No console/loader rotation on portrait UMPCs** (`kern.vt.rotate` does not exist) — bsdinstall
  renders sideways on the GPD Pocket 4; rotation is a desktop-layer concern only.
- **Surface SAM keyboard/touchpad** is dead on Laptop 1-6 / Book 3 / Studio → an external USB
  keyboard+mouse is required even during install. Type Cover works (USB-HID).
- **`efibootmgr` runs outside the chroot,** with the path under `${MOUNTPOINT}`. Inside, it cuts the path of the loader by
  the length of the real mount point, and the entry leads to a file that is not there.
- **`efibootmgr` ≠ Linux.** FreeBSD's takes `-l /path/to/loader.efi`, not `--disk`/`--part`.
  Don't copy a Linux invocation.

## Known patterns and pitfalls

- **Nothing is erased before `may_be_erased`** (`tui/progress.sh`: `disk_refusal`, then YES or `--erase`). It is asked
  before the marks of a finished base system are deleted as well: a "no" there must leave them. No `--force`.
- **What would be lost is described in one place** (`disk_description`): the windows before ERASE and before YES show the
  same. It names a pool that has more disks, what is in use right now, and a disk without partitions that is not empty.
  ERASE is asked for when the chosen disk is not empty, whatever is on the others. **What a disk says about itself goes
  through `_plain`** (names of pools, paths, model, serial number): the windows act on `\n` and on escape sequences. And
  a number from a label is checked before `[[ -gt ]]`: a pool can have a line feed and `vdev_children: part[$(…)]` in its name.
- **No name of a disk in the fstab, and no label another disk can have** (`_emit_partition_step`). `zfsboot` gives every
  disk the same labels and then goes by them: next to another FreeBSD it formatted `/dev/gpt/efiboot0`, the ESP of THAT
  disk. And `nda0p3` as swap is somebody else's partition once one more disk is in. So `own_zfsboot` runs a copy of
  zfsboot with a number behind every label and without its `zpool export -f` and `geli detach -f` of everything, and
  `own_names` puts labels in the fstab. A UFS root goes by the label of the file system: encrypted, which name its
  provider gets is up to the loader. New FreeBSD: look at `zfsboot_takes_names` first; when it says no, `zfs_refusal`
  keeps ZFS away from machines with another FreeBSD.
- **Compare a device with `kern.disks` (`_whole_disk`), do not cut the end off its name:** the medium of 15.1 is `da0s2a`.
- **`bsddialog` is not a TUI backend here.** `check_dependencies` and `init_dialog` both ask `_find_dialog_backend`
  (`lib/dialog.sh`), which counts the bundled gum — on the install media it is the only usable one.
- **Preset skip stops at `screen_user_config`** when anything in `ACCOUNT_VARS` (`lib/constants.sh`) is empty, then goes
  to the summary. `validate_config` requires the same list. Going back from that screen ends the skip.
- **Back never lands on `screen_preset_save`** (`run_wizard`): "No" there returned to the summary and its errors.
- **Noctalia is not in this installer** (decided 31.12.2026: version 5 is another program, version 4 needs a quickshell of
  its own). An option this version does not know, from an old preset or config, is skipped: a warning, and a window from
  `say_dropped_options` when somebody is there.
- **A desktop is not in every package branch every day** (02.01.2027, FreeBSD 15: no kde and gnome in latest, no lxqt in
  quarterly). `desktop_missing_in` reads the catalogue of the branch: the wizard asks it, and `preflight` before the disk is
  erased. With a base system there the phase asks (`_offer_other_branch`) and changes the branch in the new system, because
  `PKG_BRANCH` gets there with bsdinstall only. Hyprland never stops an installation.
- **gum splits `--selected` on commas** — escape them as `\,`.
- **gum is unpacked into a new `mktemp -d` directory in every run** and deleted by `remove_bundled_gum` in the exit trap.
  Never a fixed path under `/tmp`: root would run what another user put there. The shell function `gum()` calls it,
  `PATH` stays as it was: anybody can read the name of the directory, and once it is deleted that name is free.
- **The keymap of the console is not that of Xorg.** `_setup_x11_keyboard` writes `00-keyboard.conf`, and for SDDM
  `sddm_xkb_layout` as well: its `Xsetup` runs `setxkbmap -layout us` over it otherwise (there AltGr+L was Alt+L, the button
  Sleep). The two lists of names differ (uk → gb), one not in the wizard gets a note instead of a guess.
- **Xorg without a graphics driver needs `Driver "scfb"`** (`_setup_x11_framebuffer`, UEFI only), or it stops at "Cannot run
  in framebuffer mode". Never with a driver: the file would take it away.

The whole installer runs under `set -Eeuo pipefail` + `shopt -s inherit_errexit`. The classic
set-e / pipefail / dialog-arity traps carried over from the Linux family that STILL apply:

- **`(( var++ ))` at `var=0` returns exit 1 under `set -e`** — always append `|| true`.
- **`cmd | grep …` inside `$()` aborts on no-match** (grep exits 1 + pipefail) BEFORE you can
  test `[[ -z "$var" ]]` — append `|| true` to the `$()`.
- **Never `[[ -n "$x" ]] && cmd` as a standalone statement** — if the test is false the line
  returns 1 and set -e fires. Use a full `if`. Don't let a function END on a failing test.
- **`dialog_*` arity** (see above) — adding a prompt arg to menu/radiolist/checklist, or the
  wrong number of state fields, makes the wizard bounce back to the previous screen.
- **Cancel == TUI_BACK** — a dialog cancel is not an abort; return codes drive `run_wizard`.
- **Passwords/hashes never in argv** (visible in `ps`) — `generate_password_hash` uses
  `openssl passwd -6 -stdin`; the setup script pipes the hash into `pw … -H 0` via stdin.
- **`config_save` uses `${VAR@Q}`** (bash 4.4+) and puts a new 0600 file (mktemp) in place of the old one: it holds
  hashes, and a file already there keeps its owner.
- **A config or a preset is data, never code.** `--install` without `--config` reads a fixed name from `/tmp`, where
  anybody can put a file. `_config_plain_lines` passes only known names with plain text as the value; one other line and
  nothing is loaded. Plain text can still run later, so `_config_values_fit` checks the values: sizes are numbers (bash
  works out `a[$(…)]` in `[[ -gt ]]`), the rest has nothing a shell acts on, because it gets into the bsdinstall script
  and `chroot_sh`. A new numeric variable goes on its list, a new free-text one on the list of exceptions.
- **The config of the fixed name in `/tmp` has to belong to root or to whoever ran `sudo` or `doas`** (`config_is_ours`, decided 30.12.2026)
  and nobody else may write to it. One named with `--config` is always taken. After `su` nobody knows who asked: name the file.
- **The script for bsdinstall is a new file in every run** and is deleted on exit; `BSDINSTALL_SCRIPT=<path>` keeps it.
- **The exit trap takes down only what this process has mounted** (`_TARGET_MOUNTED`): it used to run
  `zpool export zroot` even after `--help`, next to an installation in progress.
- **Never `eval` external data** (`blkid`/`gpart`/`pciconf` output, config lines) — parse with
  `read`/`case`/`declare`. A crafted partition label can carry code.
- **stderr redirect vs dialog UI** — when stderr is redirected to the log, `dialog` is invisible;
  `try()` restores fd 4 before showing the recovery menu (`if { true >&4; } 2>/dev/null; then
  exec 2>&4; fi`).
- **`dialog` missing in fresh chroot** — `try()` falls back to a `read -r` text menu.
- **Killing `tee` cascade-kills the running command** (SIGPIPE) — don't kill tee mid-phase.
- **`if cmd; then …; fi` without `else` resets `$?` to 0** — cosmetic "Failed (exit 0)" in
  `try()`; detection still works via `PIPESTATUS`.
- **Heredoc expansion side in `bsdinstall.sh`** — `_emit_setup_script` is expanded on the HOST so
  CONFIG_VARS interpolate; `%q`-quote anything (hashes, usernames) that lands in the generated
  file, and double-escape `\\` inside the inner `login.conf` heredoc.
- **`pciconf -lv` has two id formats** — `vendor=0x… device=0x…` (new) AND `chip=0xDDDDVVVV`
  (legacy: device = high 16 bits, vendor = low 16). The parser must handle both.
  And a device FreeBSD has no name for has no line `device = …`: it is printed as "unnamed device", not left out.
- **RAM is `hw.physmem` in BYTES** — not `hw.realmem` (PCI-hole) or `hw.usermem`.
- **`kenv -q`** — the `-q` is load-bearing under set -e (silent on missing key); whitebox SMBIOS
  can be empty ("To Be Filled By O.E.M.").
- **The network is there when a download works** (`_downloads_work`, `fetch`); `ping` is only asked second, many networks
  drop it.
- **A dry run keeps its settings in `…-dry-run.conf`**: `--install` without `--config` reads the fixed name.
- **`ping -t SECONDS`** on FreeBSD is the overall timeout (Linux uses `-W`); used by
  `ensure_dns`/`has_network`.
- **`is_supported_arch` is amd64-only and NOT bypassable** — an amd64 install can't succeed on
  aarch64 (Snapdragon Surface). Gated first in `screen_welcome`, before anything destructive.
- **Files in `lib/` are SOURCED, never executed** — each begins with the shebag +
  `source "${LIB_DIR}/protection.sh"`, which aborts unless `$_FREEBSD_INSTALLER` is set
  (tests must export it).

## Running tests

```bash
bash tests/test_config.sh        # Config save/load round-trip
bash tests/test_config_values.sh # a config is read, never run
bash tests/test_teardown.sh      # whose pool is exported at the end, the script for bsdinstall
bash tests/test_hardware.sh      # Hardware detection / parsing
bash tests/test_checkpoint.sh    # Checkpoint set/reached/migrate
bash tests/test_resume.sh        # --resume after a restart: which disk, read-only, never partitions
bash tests/test_pool_name.sh     # Next to another FreeBSD: a free pool name, only our own disk is let go
bash tests/test_ufs_geli.sh      # Encrypted UFS: our partition step in the script for bsdinstall, run with stubs
bash tests/test_validate.sh      # validate_config() pre-install safety gate
bash tests/test_preset_wizard.sh # preset skip, way back, gum commas, TUI backend check, example preset
bash tests/test_bundled_gum.sh   # where gum is run from: new directory in every run, PATH as it was, nothing left
bash tests/test_refusal.sh       # when nothing may be erased: other disks, the medium, no YES typed
bash tests/test_own_names.sh     # labels no other disk has: the ESP that is formatted, the fstab
bash tests/test_efi_entry.sh     # the entry in the firmware leads to a file that is there
bash tests/test_rest.sh          # network, dry run, marks of phases, hooks, what stays in the new system
bash tests/test_accounts.sh      # passwords, accounts, sudo, the shell, what presets carry
bash tests/test_interrupted.sh   # menu after a failure, a second installer, the log, going on in the same session
bash tests/test_bsdinstall.sh    # bsdinstall script generation (ZFS/UFS/GELI, injection safety)
bash tests/test_loader_conf.sh   # loader.conf writes (dotted knobs, idempotence, no dotted sysrc)
bash tests/test_devfs_rules.sh   # devfs.rules ruleset (input/* + backlight/*, one shared section)
bash tests/test_x11.sh           # the keyboard of the login screen, a picture without a driver
bash tests/test_pkg_branch.sh    # pkg repo branch: ${ABI} verbatim, BOTH repos, before bootstrap, preset injection
bash tests/test_desktop_branch.sh # the desktop is in the chosen branch before the disk is erased, and when it goes on
bash tests/shellcheck.sh         # Static analysis (needs shellcheck)
```

Tests are standalone (no root/hardware); they export `_FREEBSD_INSTALLER=1`, `DRY_RUN=1`,
`NON_INTERACTIVE=1` and override paths in `lib/constants.sh` (which uses `: "${VAR:=default}"`,
not `readonly`, so values can be overridden).

## How to add a TUI screen

1. Create `tui/new_screen.sh` with `screen_new_screen()` returning TUI_NEXT/BACK/ABORT.
2. `source "${TUI_DIR}/new_screen.sh"` in `install.sh`.
3. Add `screen_new_screen` to the `register_wizard_screens` list in `run_configuration_wizard()`.
4. Set + `export` any CONFIG_VARS the screen produces.

## How to add a config variable

1. Add the name to `CONFIG_VARS[]` in `lib/constants.sh` (with an inline value comment).
2. Set + `export` it in the owning TUI screen.
3. Consume it in the relevant `lib/` module (and emit it into the bsdinstall script if it
   affects the base install — see `_emit_*_preamble` / `_emit_setup_script`).

## How to add an installation phase

1. Add the checkpoint name to `CHECKPOINTS[]` in `lib/constants.sh`.
2. Write the phase function in the appropriate `lib/` module (touch the target only via
   `chroot_*`; wrap fallible steps in `try`).
3. Add a `_run_phase "<cp>" "Description" <function>` line in `screen_progress()`
   (`tui/progress.sh`), in order.
4. The checkpoint gating is handled by `_run_phase` — it skips the phase if the checkpoint
   already exists and sets it on success.

## Pointers

- **`docs/DESIGN.md`** — the full research brief / spec: bsdinstall ZFS+UFS templates, hardware
  detection cheat-sheet (Linux probe → FreeBSD command), graphics matrix (drm-kmod + AMD Phoenix
  firmware flavors, panic conditions), desktop matrix (DE → pkg/DM/services), device caveats
  (GPD Pocket 4 MT7922 WiFi BLOCKER + no console rotation; Surface SAM), system config snippets,
  the live-media bootstrap sequence, and the open risks / low-confidence items to verify on real
  hardware.
- **`docs/HANDOFF.md`** — implementation status / what's wired vs TODO.
- **`docs/LIVE-TEST.md`** — field runbook for testing on real hardware: live-media bootstrap
  one-liners, the fix→`git pull`→re-run loop, per-device prep (PC / GPD Pocket 4 / Surface), and
  the "watch list" of structurally-verified-only paths to confirm on first hardware run.
- **`docs/LIVE-USB-CHECKLIST.md`** — per-machine live-USB checklist for the laptop candidates
  (read-only `tests/live-hw-check.sh` first, then the install run); complements LIVE-TEST.md.
- **`docs/DAILY-DRIVER-AUDIT.md`** — laptop daily-driver audit: candidate ranking + verdicts
  that drove the `laptop` phase (suspend/backlight/touchpad/moused policy).
