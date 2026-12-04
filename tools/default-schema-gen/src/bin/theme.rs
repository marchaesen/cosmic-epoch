//! Regenerates the cosmic-theme keys that cosmic-settings ships in `default_schema`.
//!
//! Values come from the same `Theme::{dark,light}_default()` and
//! `ThemeBuilder::{dark,light}()` constructors the desktop falls back to at runtime,
//! serialized with the same serializer `cosmic-config` uses when it writes a key: see
//! `ConfigTransaction::set` in `cosmic-config/src/lib.rs`. Matching that serializer
//! exactly is what makes the output byte-identical to the files already in the tree.

use cosmic_theme::{Theme, ThemeBuilder};

/// Keys this generator owns for `Theme`. Extend this list when a new `Theme` field
/// needs a shipped default; every entry becomes one file named after the key.
fn keys(theme: &Theme) -> Vec<(&'static str, String)> {
    let pretty = ron::ser::PrettyConfig::new();
    vec![
        (
            "list_button",
            ron::ser::to_string_pretty(&theme.list_button, pretty.clone()).unwrap(),
        ),
        (
            "frosted_maximized_apps",
            ron::ser::to_string_pretty(&theme.frosted_maximized_apps, pretty).unwrap(),
        ),
    ]
}

/// Keys this generator owns for `ThemeBuilder`.
///
/// Only `frosted_maximized_apps` was missing from the tree. The four sibling
/// `frosted_*` booleans are emitted alongside it as verification anchors: they
/// already exist in `default_schema`, so `regen.sh` comparing them byte-for-byte
/// proves this serializer matches the one that produced the shipped files. They
/// must stay in the list — dropping them removes the only check that the new key
/// is written the same way as its neighbours.
fn builder_keys(builder: &ThemeBuilder) -> Vec<(&'static str, String)> {
    let pretty = ron::ser::PrettyConfig::new();
    vec![
        (
            "frosted_maximized_apps",
            ron::ser::to_string_pretty(&builder.frosted_maximized_apps, pretty.clone()).unwrap(),
        ),
        (
            "frosted_windows",
            ron::ser::to_string_pretty(&builder.frosted_windows, pretty.clone()).unwrap(),
        ),
        (
            "frosted_system_interface",
            ron::ser::to_string_pretty(&builder.frosted_system_interface, pretty.clone()).unwrap(),
        ),
        (
            "frosted_panel",
            ron::ser::to_string_pretty(&builder.frosted_panel, pretty.clone()).unwrap(),
        ),
        (
            "frosted_applets",
            ron::ser::to_string_pretty(&builder.frosted_applets, pretty).unwrap(),
        ),
    ]
}

fn write_keys(dir: &str, entries: Vec<(&'static str, String)>) {
    std::fs::create_dir_all(dir).unwrap_or_else(|e| panic!("create {dir}: {e}"));
    for (key, data) in entries {
        let path = format!("{dir}/{key}");
        std::fs::write(&path, data).unwrap_or_else(|e| panic!("write {path}: {e}"));
    }
}

fn main() {
    let out = match std::env::args().nth(1) {
        Some(out) => out,
        None => {
            eprintln!("usage: gen-theme <outdir>");
            std::process::exit(2);
        }
    };

    write_keys(
        &format!("{out}/com.system76.CosmicTheme.Dark/v2"),
        keys(&Theme::dark_default()),
    );
    write_keys(
        &format!("{out}/com.system76.CosmicTheme.Light/v2"),
        keys(&Theme::light_default()),
    );
    write_keys(
        &format!("{out}/com.system76.CosmicTheme.Dark.Builder/v2"),
        builder_keys(&ThemeBuilder::dark()),
    );
    write_keys(
        &format!("{out}/com.system76.CosmicTheme.Light.Builder/v2"),
        builder_keys(&ThemeBuilder::light()),
    );

    println!("gen-theme: wrote Dark, Light and Builder keys under {out}");
}
