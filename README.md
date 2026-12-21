# ASUS Control for Noctalia

Manage performance profiles, charge limits, keyboard backlight, and sensors on ASUS laptops, including models without ROG hardware.

**Tested on:** ASUS Vivobook 16 M1607KA with Noctalia 5.8.0 and asusctl 6.5.0. On other models, available controls depend on what the system reports.

[Installation, usage, and troubleshooting](asus-control/README.md) · [MIT license](asus-control/LICENSE)

## Development

From the repository root, with Noctalia, the Luau CLI, and Python 3.11+ installed:

```sh
noctalia plugins lint ./asus-control
tests/run_tests.sh
python3 -B tests/test_catalog.py
```

The Luau tests simulate D-Bus and do not change hardware settings. Set `LUAU_BIN` to use a Luau executable outside `PATH`.
