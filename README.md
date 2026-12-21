# ASUS Control for Noctalia

Performance profiles, AC/battery auto-switching, battery charge limit, keyboard backlight, sensors, and optional hardware extras for **generic ASUS laptops** (Vivobook, Zenbook, ExpertBook, ProArt, TUF, and ROG) running [`asusd` / `asusctl`](https://github.com/OpenGamingCollective/asusctl).

Inspired by [GenuineMoron's `rog-control`](https://github.com/noctalia-dev/community-plugins/tree/main/rog-control), adapted for non-ROG ASUS laptops that often lack Aura USB RGB controllers, GPU MUX switches, Slash lighting, or `k10temp`/`coretemp` sensors.

## What makes it work well on generic ASUS laptops

- **Event-driven, zero idle polling:** uses `gdbus monitor` streams for `asusd`, UPower, and (if present) `supergfxd`. Live sysfs sensors are only read once per second while the panel is open.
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

Add this repository as a local or git plugin source, or clone it into your Noctalia plugins directory:

```sh
git clone https://github.com/reynelfe/noctalia-asus-control.git
```

For development/testing with Noctalia:

```sh
noctalia plugins lint ./noctalia-asus-control
```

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

- **ASUS Vivobook 16 M1607KA** (AMD APU, `amd-pmf` + `asus-nb-wmi`, single-color keyboard via `org.freedesktop.UPower.KbdBacklight`, `acpitz`/`amdgpu`/`nvme` temps, `asus` hwmon dual-fan reporting)
- `asusctl` / `asusd` **6.5.0**
- `UPower` **1.91.6**
- `Noctalia` **5.8.0** (CachyOS, kernel `7.3.10-1-cachyos`)

## Credits

- Based on the architecture of [ROG Control](https://github.com/noctalia-dev/community-plugins/tree/main/rog-control) by GenuineMoron (MIT License).
- Powered by [OpenGamingCollective/asusctl](https://github.com/OpenGamingCollective/asusctl).
