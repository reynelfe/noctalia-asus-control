"""Check the files Noctalia discovers and exports from a Git plugin source."""

from pathlib import Path
import tomllib
import unittest


ROOT = Path(__file__).resolve().parents[1]


def load_toml(path):
    with path.open("rb") as config:
        return tomllib.load(config)


class CatalogTest(unittest.TestCase):
    def test_git_source_contains_an_exportable_plugin(self):
        catalog = ROOT / "catalog.toml"
        self.assertTrue(catalog.is_file(), "Git sources require a root catalog.toml")
        entries = load_toml(catalog)["plugin"]
        self.assertEqual([entry["id"] for entry in entries], ["reynelfe/asus-control"])
        entry = entries[0]
        plugin_dir = ROOT / entry["id"].split("/", 1)[1]
        manifest = load_toml(plugin_dir / "plugin.toml")
        for key in ("id", "name", "version", "author", "license", "icon",
                    "description", "tags", "dependencies", "plugin_api"):
            self.assertEqual(entry[key], manifest[key], key)
        for category in ("widget", "panel", "shortcut", "service"):
            for component in manifest[category]:
                self.assertTrue((plugin_dir / component["entry"]).is_file(), component)
        for asset in ("lib/model.luau", "lib/power.luau", "translations/en.json",
                      "translations/es.json", "README.md", "LICENSE"):
            self.assertTrue((plugin_dir / asset).is_file(), asset)


if __name__ == "__main__":
    unittest.main()
