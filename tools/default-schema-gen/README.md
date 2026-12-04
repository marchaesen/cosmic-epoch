# default-schema-gen

Regenerates the `cosmic-settings` shipped defaults in
`cosmic-settings/resources/default_schema/` from the Rust structs that define them,
so the files on disk cannot drift from the code.

## Why this exists

When a config key exists in a Rust struct but has no file in `default_schema`,
`cosmic-config` cannot resolve a system default. Every component that reads the
config logs a `GetKey` error at startup and falls back to the compiled `Default`.
That produced a wall of boot-time errors, and in one case a real visual bug: with
`list_button` missing, `Theme::default()` resolved through `preferred_theme()` to
`dark_default()`, so light mode silently used the dark button colours.

Hand-writing these files invites subtle mismatches. Generating them from the same
constructors the desktop uses at runtime does not.

## Usage

```sh
./regen.sh           # check only: report any file that differs from the Rust defaults
./regen.sh --apply   # regenerate and write into default_schema
```

`regen.sh` exits non-zero when the tree is out of sync, so it works as a check.

## What it covers

| Config | Version | Keys | Serializer |
| --- | --- | --- | --- |
| `com.system76.CosmicTheme.Dark` | v2 | `list_button`, `frosted_maximized_apps` | `ron::ser::to_string_pretty` |
| `com.system76.CosmicTheme.Light` | v2 | `list_button`, `frosted_maximized_apps` | `ron::ser::to_string_pretty` |
| `com.system76.CosmicTheme.Dark.Builder` | v2 | the five `frosted_*` booleans | `ron::ser::to_string_pretty` |
| `com.system76.CosmicTheme.Light.Builder` | v2 | the five `frosted_*` booleans | `ron::ser::to_string_pretty` |
| `com.system76.CosmicComp` | v1 | 21 of 22 `CosmicCompConfig` fields | compact `ron::to_string` |

The `.Builder` configs back `ThemeBuilder`, a separate `#[version = 2]` struct from
`Theme`. It gained `frosted_maximized_apps` at the same time `Theme` did, but only
`Theme` got the shipped default, so `ThemeBuilder` was one key short of its 22
fields. Of the five `frosted_*` keys generated for each `.Builder` config, four
already existed; they are emitted as verification anchors, so `regen.sh` comparing
them byte-for-byte proves the serializer still matches the shipped files. Do not
trim them from the list.

The two serializers are not interchangeable. Theme keys must match what
`cosmic-config` itself writes (`ConfigTransaction::set` in
`cosmic-config/src/lib.rs`, which uses `to_string_pretty` with a default
`PrettyConfig`). The cosmic-comp keys must match the compact `input_touchpad`
file already shipped in the tree. Using the wrong one yields valid RON that
differs byte-for-byte from what is expected.

`com.system76.CosmicComp/v1` is **not** a legacy directory. cosmic-comp calls
`Config::new("com.system76.CosmicComp", 1)` and no v2 schema exists, so v1 is the
current version for that config.

## Deliberate omissions

- **`input_touchpad`** is never generated. Its shipped value differs from `Default`
  — it omits `disable_while_typing` and sets `scroll_config` — so regenerating it
  would silently change touchpad behaviour.
- Only keys that were missing from the tree are generated. This tool is not meant
  to rewrite every file in `default_schema`; adding a key here is a deliberate act.

## Adding a key

Add the field to the list in `src/bin/theme.rs` (`keys` for `Theme`,
`builder_keys` for `ThemeBuilder`) or `src/bin/comp.rs`
(the `dump!` invocation), then run `./regen.sh --apply` and review the diff in the
`cosmic-settings` submodule.

## Notes

- `ron` 0.12 emits `r#None` (a raw identifier) for enum variants literally named
  `None`, visible in `workspaces` and `input_touchpad_override`. It round-trips
  correctly; leave it alone.
- v2 theme components store colours as 8-bit hex, so `f32 -> hex -> f32` is lossy
  by design. The invariant to check is textual canonicity —
  `reserialize(parse(x)) == x` — not value equality.
- Building `gen-theme` pulls in libcosmic's vendored iced, which takes a couple of
  minutes on a cold cache.
