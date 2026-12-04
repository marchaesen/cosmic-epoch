//! Regenerates the cosmic-comp keys that cosmic-settings ships in `default_schema`.
//!
//! Unlike the theme keys, these use compact `ron::to_string`. That is not a stylistic
//! choice: the `input_touchpad` file already in the tree is compact, and the generated
//! siblings have to match it. `to_string_pretty` here produces valid RON that differs
//! byte-for-byte from what is shipped.
//!
//! cosmic-comp reads this config as version 1 (`Config::new("com.system76.CosmicComp", 1)`)
//! and no v2 exists, so `v1` here is the current schema, not a legacy fallback.

use cosmic_comp_config::CosmicCompConfig;

/// Writes one file per field, named after the field.
///
/// `input_touchpad` is intentionally excluded: the shipped value differs from
/// `Default` (it omits `disable_while_typing` and sets `scroll_config`), so
/// regenerating it would silently change touchpad behaviour.
macro_rules! dump {
    ($dir:expr, $config:expr, $($field:ident),* $(,)?) => {{
        let mut count = 0usize;
        $(
            let path = format!("{}/{}", $dir, stringify!($field));
            let data = ron::to_string(&$config.$field)
                .unwrap_or_else(|e| panic!("serialize {}: {e}", stringify!($field)));
            std::fs::write(&path, data).unwrap_or_else(|e| panic!("write {path}: {e}"));
            count += 1;
        )*
        count
    }};
}

fn main() {
    let out = match std::env::args().nth(1) {
        Some(out) => out,
        None => {
            eprintln!("usage: gen-comp <outdir>");
            std::process::exit(2);
        }
    };

    let dir = format!("{out}/com.system76.CosmicComp/v1");
    std::fs::create_dir_all(&dir).unwrap_or_else(|e| panic!("create {dir}: {e}"));

    let config = CosmicCompConfig::default();
    let count = dump!(
        dir,
        config,
        workspaces,
        pinned_workspaces,
        input_default,
        input_touchpad_override,
        input_devices,
        xkb_config,
        keyboard_config,
        autotile,
        autotile_behavior,
        active_hint,
        focus_follows_cursor,
        cursor_follows_focus,
        focus_follows_cursor_delay,
        descale_xwayland,
        xwayland_eavesdropping,
        edge_snap_threshold,
        accessibility_zoom,
        appearance_settings,
        cursor_hide_timeout,
        cursor_shake_to_find,
        activation_policy,
    );

    println!("gen-comp: wrote {count} keys to {dir}");
}
