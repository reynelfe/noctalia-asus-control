# ASUS Control for Noctalia

Performance profiles, AC/battery auto-switching, battery charge limit, keyboard backlight, sensors, and optional hardware extras for ASUS laptops running [`asusd` / `asusctl`](https://github.com/OpenGamingCollective/asusctl).

This repository is a Noctalia plugin source in the catalog layout: a `catalog.toml` at the repository root indexes the plugin in the `asus-control/` subdirectory. The plugin ID is `reynelfe/asus-control`.

Inspired by [GenuineMoron's `rog-control`](https://github.com/noctalia-dev/community-plugins/tree/main/rog-control), adapted for non-ROG ASUS laptops that often lack Aura USB RGB controllers, GPU MUX switches, Slash lighting, or `k10temp`/`coretemp` sensors.

> **Compatibility:** only the Vivobook listed under [Tested hardware](#tested-hardware) has been tested. Other ASUS models (for example Zenbook, ExpertBook, ProArt, TUF, and ROG) are **capability-dependent**: the panel and service expose only the controls and sensors that `asusd`, UPower, `supergfxd`, and sysfs actually report on your machine. A missing control normally means the firmware, kernel drivers, or daemons on that model do not expose it — not that the plugin failed to load.

## What makes it work well on generic ASUS laptops

- **Event-driven:** uses `gdbus monitor` to discover `asusd`, UPower, and `supergfxd` and track changes without regularly polling hardware in the background. Live sysfs sensors are read once per second only while the panel is open.
- **Generic keyboard backlight fallback:** if `asusd` does not expose `xyz.ljones.Aura` (common on Vivobook and Zenbook models), the plugin automatically falls back to `org.freedesktop.UPower.KbdBacklight` with live signal tracking and OSD feedback.
- **Direct battery charge limit (20–100%):** sets `ChargeControlEndThreshold` via `asusd` with `60%` / `80%` / `100%` quick presets, `±5%` steppers, and a **Charge to 100% once** action (`OneShotFullCharge`). Falls back to UPower's `EnableChargeThreshold` toggle when `asusd` does not expose the property.
- **Power automation in the panel:** toggle AC/battery auto-switching (`ChangePlatformProfileOnAc`, `ChangePlatformProfileOnBattery`), pick separate default profiles for AC and battery, and toggle CPU EPP linking (`PlatformProfileLinkedEpp`).
- **Broader sensor detection:** reads CPU temperature from `coretemp`, `k10temp`, or `zenpower`, falling back to `acpitz` (`System`), plus `amdgpu` (`GPU`), `nvme` (`SSD`), and `asus` hwmon fans (falling back to `acpi_fan`).
- **Optional ROG/TUF/ProArt extras:** Panel overdrive, Boot sound (POST), Graphics mode (`supergfxd` or `asusd` queued `dgpu_disable`/`gpu_mux_mode`), Aura effects/RGB theme matching, and Slash lighting appear automatically when reported by the hardware.
- **Localized:** English (`en`) and Spanish (`es`).

## Plugin

| Field | Value |
| --- | --- |
| ID | `reynelfe/asus-control` |
| Entries | Bar widget: `bar`; panel: `panel`; shortcut: `mode`; service: `service` |
| Plugin API | `43` |
| License | MIT |

## Requirements

- An ASUS laptop with [`asusctl`](https://github.com/OpenGamingCollective/asusctl) installed and `asusd.service` running.
- `busctl` (systemd) and `gdbus` (glib2) in `PATH`.
- Optional: `UPower` (for generic keyboard backlight fallback via `org.freedesktop.UPower.KbdBacklight` and charge-threshold fallback).
- Optional: `asus-shutdown.service` (or `supergfxd`) if your laptop supports graphics mode switching.

## Installation

Noctalia 5.8 discovers plugins from *plugin sources*. This repository uses the catalog layout described above (`catalog.toml` at the root, plugin in `asus-control/`), so install it either as a local path source pointing at a checkout, or — once that layout is published to GitHub — as a git source that Noctalia clones and updates for you.

### Local path source (works from a checkout)

Clone the repository and register the **checkout root** as a path source. The path source points at the root, where `catalog.toml` lives; do not clone directly into the local plugins directory, and do not point the source at the `asus-control/` subdirectory.

```sh
git clone https://github.com/reynelfe/noctalia-asus-control.git
cd noctalia-asus-control
noctalia msg plugins source add asus-control-dev path "$(pwd)"
noctalia msg plugins enable reynelfe/asus-control
```

### Git source (once the catalog layout is published)

```sh
noctalia msg plugins source add asus-control git https://github.com/reynelfe/noctalia-asus-control
noctalia msg plugins enable reynelfe/asus-control
```

This fetches the source, indexes the plugin from `catalog.toml`, and enables it. Until these changes are published, use the local path source with an updated checkout.

### Optional: symlink into the local plugins directory

If you prefer the built-in local source over a path source, symlink the plugin subdirectory (not the repository root) into Noctalia's local plugins directory:

```sh
mkdir -p "${XDG_DATA_HOME:-$HOME/.local/share}/noctalia/plugins"
ln -s "$PWD/asus-control" "${XDG_DATA_HOME:-$HOME/.local/share}/noctalia/plugins/asus-control"
noctalia msg plugins enable reynelfe/asus-control
```

Plugins placed there are discovered as the local source, but they still have to be enabled before they activate.

### Lint

From the root of this repository, lint the plugin subdirectory:

```sh
noctalia plugins lint ./asus-control
```

## Usage

- **Bar widget (`bar`):** shows the active performance mode as an icon (optionally with the mode name next to it when `show_label` is on). Hover for a tooltip with the mode, battery charge limit, keyboard backlight, and graphics mode when available. Click to open the panel. With `scroll_changes_mode` on (the default), one vertical scroll flick over the icon steps to the next/previous performance mode.
- **Control Center shortcut (`mode`):** a tile showing the current mode. Click it to step to the next mode; right-click to open the panel.
- **Panel (`panel`):** opened from the bar widget, the Control Center tile, or `noctalia msg panel-toggle reynelfe/asus-control:panel`. It shows only the sections your hardware supports: performance profiles, AC/battery auto-switching and per-source default profiles, CPU EPP linking, battery charge limit (presets, steppers, and "charge to 100% once"), keyboard backlight and Aura/RGB controls, graphics mode, panel overdrive, boot sound, Slash lighting, and live sensor readings. Sensors are read once per second only while the panel is open.

## Troubleshooting and diagnostics

- **Bar icon shows a plain laptop glyph instead of the mode icon:** the service could not reach `asusd`. The bar tooltip shows the current error (for example, "asusd isn't running", "asusd doesn't expose platform controls on this machine", or "busctl and gdbus are needed (systemd and glib2)"). Check that `asusd.service` is running and that `busctl` and `gdbus` are in `PATH`.
- **Recovery is automatic in most cases:** the service monitors the D-Bus names of `asusd`, UPower, and `supergfxd` even before they appear. It restarts closed streams and retries failed platform refreshes on its update tick (every 20 seconds). Restarting a backend normally does not require restarting Noctalia.
- **Manual refresh:** force a re-read of all backends over IPC:

  ```sh
  noctalia msg plugin reynelfe/asus-control:service all refresh
  ```

- **Failed actions are reported, not silent:** when a mode change, charge-limit change, or similar action fails, the plugin shows an error notification naming the action. A control being absent from the panel usually means the hardware/daemons do not report it (see the compatibility note above); a control that is present but errors is worth reporting with your `asusctl` version and the relevant `asusd` journal output.
- **Diagnostics to include in a bug report:** laptop model, `asusctl`/`asusd` version, UPower version if relevant, Noctalia version, whether `asusd.service` / `supergfxd` are running, and any error notification or bar-tooltip message shown.

## Settings

| Setting | Scope | Default | Description |
| --- | --- | --- | --- |
| `show_osd` | Global | `true` | Briefly shows performance mode and keyboard lighting changes on screen. |
| `show_power_tuning` | Global | `true` | Shows AC/battery auto-switch toggles, per-source defaults, and CPU EPP linking in the panel. |
| `rgb_keyboard` | Global | `false` | Enable only for RGB Aura keyboards. Leave off for single-color or non-Aura keyboards. |
| `show_label` | Bar widget | `false` | Show the active performance mode name next to the icon on horizontal bars. |
| `scroll_changes_mode` | Bar widget | `true` | Scroll vertically over the bar icon to step between performance modes. |

## IPC

```sh
noctalia msg plugin reynelfe/asus-control:service all next-profile
noctalia msg plugin reynelfe/asus-control:service all previous-profile
noctalia msg plugin reynelfe/asus-control:service all next-kbd-brightness
noctalia msg plugin reynelfe/asus-control:service all previous-kbd-brightness
noctalia msg plugin reynelfe/asus-control:service all next-aura
noctalia msg plugin reynelfe/asus-control:service all previous-aura
noctalia msg plugin reynelfe/asus-control:service all set-charge-limit 80
noctalia msg plugin reynelfe/asus-control:service all refresh
noctalia msg panel-toggle reynelfe/asus-control:panel
```

## Tested hardware

Tested only on the machine below. Everything else is capability-dependent (see the compatibility note at the top); no other models are claimed as tested.

- **ASUS Vivobook 16 M1607KA** (AMD APU, `amd-pmf` + `asus-nb-wmi`, single-color keyboard via `org.freedesktop.UPower.KbdBacklight`, `acpitz`/`amdgpu`/`nvme` temps, `asus` hwmon dual-fan reporting)
- `asusctl` / `asusd` **6.5.0**
- `UPower` **1.91.6**
- `Noctalia` **5.8.0** (CachyOS, kernel `7.3.10-1-cachyos`)

## Credits

- Based on the architecture of [ROG Control](https://github.com/noctalia-dev/community-plugins/tree/main/rog-control) by GenuineMoron (MIT License).
- Powered by [OpenGamingCollective/asusctl](https://github.com/OpenGamingCollective/asusctl).
