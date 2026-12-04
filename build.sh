#!/usr/bin/env bash
#
# Build the COSMIC desktop from this checkout and install it onto the running
# system.
#
# Two install modes are supported:
#
#   overlay  (default)  rsync the staged tree straight over /usr and /etc
#   sysext              install as a systemd-sysext extension image
#
# Select one with INSTALL_MODE=overlay|sysext.
#
set -euo pipefail

repo_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$repo_dir"

stage_dir="$repo_dir/cosmic-sysext"
manifest_dir="/var/lib/cosmic-epoch"
manifest="$manifest_dir/installed.manifest"
cgroup="bitbakecomp"
install_mode="${INSTALL_MODE:-overlay}"

# A staged tree much smaller than this means the build produced almost nothing,
# so installing it would strip a working desktop instead of updating it.
min_staged_files=200

log() { printf '\n\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# cosmic-greeter hands the login to greetd, which authenticates the user session
# through /etc/pam.d/greetd. That file belongs to the greetd package, so it is
# only checked here, never modified: without pam_gnome_keyring.so in it, the
# login keyring stays locked and prompts for the password after every login.
check_greetd_pam() {
    local pam_file=/etc/pam.d/greetd
    [[ -f $pam_file ]] || return 0

    local type
    for type in auth session; do
        grep -Eq "^[[:space:]]*${type}[[:space:]]+[^[:space:]]+[[:space:]]+pam_gnome_keyring\.so" "$pam_file" ||
            warn "$pam_file has no '$type optional pam_gnome_keyring.so' line; the login keyring will not unlock at login"
    done
}

# The login screen runs its own cosmic-comp as the cosmic-greeter user, with its
# own config. cosmic-greeter does not carry the user's numlock_state over, so
# mirror the invoking user's keyboard_config into the greeter's config. The
# compositor reads it at startup, so it takes effect on the next login screen.
sync_greeter_keyboard_config() {
    local rel=cosmic/com.system76.CosmicComp/v1
    local src="${XDG_CONFIG_HOME:-$HOME/.config}/$rel/keyboard_config"
    [[ -f $src ]] || return 0

    local greeter_home
    greeter_home="$(getent passwd cosmic-greeter | cut -d: -f6)"
    [[ -n $greeter_home ]] || return 0

    local dest_dir="$greeter_home/.config/$rel"
    if sudo cmp -s "$src" "$dest_dir/keyboard_config"; then
        return 0
    fi

    echo "  syncing $src to $dest_dir"
    sudo -u cosmic-greeter mkdir -p "$dest_dir" &&
        sudo install -o cosmic-greeter -g cosmic-greeter -m 0644 "$src" "$dest_dir/keyboard_config" ||
        warn "failed to sync keyboard_config to the greeter"
}

# cosmic-greeter asks cosmic-greeter-daemon over D-Bus for each user's wallpaper
# and theme. The daemon ships no D-Bus activation file, so it only runs when its
# systemd unit is enabled; without it the login screen falls back to the default
# wallpaper. Restart it too, so a running daemon picks up the new binary.
enable_greeter_daemon() {
    local unit=cosmic-greeter-daemon.service
    systemctl cat "$unit" > /dev/null 2>&1 || return 0

    echo "  enabling $unit"
    sudo systemctl enable "$unit" &&
        sudo systemctl restart "$unit" ||
        warn "failed to enable $unit; the login screen will not show the user's wallpaper"
}

case "$install_mode" in
    overlay | sysext) ;;
    *) die "INSTALL_MODE must be 'overlay' or 'sysext', got '$install_mode'" ;;
esac

command -v just > /dev/null || die "just is not installed"
command -v rsync > /dev/null || die "rsync is not installed"

# ---------------------------------------------------------------------------
# Build under an idle cgroup so the machine stays usable. If cgroup tooling is
# missing or the controllers cannot be delegated, build without it rather than
# failing the whole run.
# ---------------------------------------------------------------------------
setup_cgroup() {
    command -v cgcreate > /dev/null && command -v cgset > /dev/null &&
        command -v cgexec > /dev/null || return 1

    sudo cgcreate -a "$(whoami)" -g cpu,io:"$cgroup" || return 1

    # cgexec needs to move the calling shell into the new cgroup.
    sudo chown root:sudo /sys/fs/cgroup/cgroup.procs || return 1
    sudo chmod 664 /sys/fs/cgroup/cgroup.procs || return 1

    local knob value
    for knob in cpu.idle:1 io.prio.class:idle cpu.weight:1 io.weight:1; do
        value="${knob#*:}"
        knob="${knob%%:*}"
        if [[ $(cat "/sys/fs/cgroup/$cgroup/$knob" 2> /dev/null) != "$value" ]]; then
            cgset -r "$knob=$value" "$cgroup" || return 1
        fi
    done
}

log "Preparing build cgroup '$cgroup'"
if setup_cgroup; then
    build_prefix=(cgexec -g "cpu,io:$cgroup")
else
    warn "could not set up cgroup '$cgroup'; building at normal priority"
    build_prefix=()
fi

# ---------------------------------------------------------------------------
# Build into a clean staging tree.
# ---------------------------------------------------------------------------
log "Staging a fresh build into $stage_dir"
[[ -n $stage_dir && $stage_dir == "$repo_dir"/* ]] || die "refusing to remove '$stage_dir'"
sudo rm -rf -- "$stage_dir"

"${build_prefix[@]}" just sysext

# ---------------------------------------------------------------------------
# Sanity-check the staged tree before it touches the live system.
# ---------------------------------------------------------------------------
[[ -d $stage_dir/usr ]] || die "no usr/ in the staged tree, build produced nothing"
[[ -d $stage_dir/usr/bin ]] || die "no usr/bin/ in the staged tree"

staged_count="$(find "$stage_dir" \( -type f -o -type l \) -printf . | wc -c)"
((staged_count >= min_staged_files)) ||
    die "staged tree holds only $staged_count files (expected >= $min_staged_files); refusing to install"
log "Staged tree looks sane ($staged_count files)"

if [[ $install_mode == sysext ]]; then
    log "Installing as a systemd-sysext extension"
    sudo rsync -a --delete "$stage_dir/" /var/lib/extensions/cosmic-sysext/
    sudo systemctl enable --now systemd-sysext
    # --mutable=auto needs systemd >= 256
    sudo systemd-sysext refresh
    check_greetd_pam
    sync_greeter_keyboard_config
    enable_greeter_daemon
    log "Done"
    exit 0
fi

# ---------------------------------------------------------------------------
# Overlay install.
#
# A plain `rsync --delete` is not usable here: the source is only the COSMIC
# subset of /usr, so --delete would wipe everything else the distro installed.
# Instead, record what this script installs and prune only the files a previous
# run installed that the current build no longer produces.
# ---------------------------------------------------------------------------
log "Installing over /usr and /etc"
sudo rsync -av --chown=root:root "$stage_dir/usr/" /usr/
sudo rsync -av --chown=root:root "$stage_dir/etc/" /etc/

log "Pruning files left behind by previous installs"
new_manifest="$(mktemp)"
stale_list="$(mktemp)"
trap 'rm -f -- "$new_manifest" "$stale_list"' EXIT

# Paths relative to / , e.g. /usr/bin/cosmic-comp
find "$stage_dir/usr" "$stage_dir/etc" \( -type f -o -type l \) -printf '%p\n' |
    sed "s|^${stage_dir}||" | LC_ALL=C sort > "$new_manifest"

if sudo test -f "$manifest"; then
    # Only ever consider paths this script is responsible for.
    sudo cat "$manifest" | LC_ALL=C sort |
        LC_ALL=C comm -23 - "$new_manifest" |
        grep -E '^/(usr|etc)/' > "$stale_list" || true

    stale_count="$(wc -l < "$stale_list")"
    if ((stale_count > 0)); then
        log "Removing $stale_count stale file(s)"
        sed 's/^/  - /' "$stale_list"
        # shellcheck disable=SC2024
        sudo xargs -r -d '\n' rm -f -- < "$stale_list"
    else
        echo "  nothing stale"
    fi
else
    echo "  no previous manifest at $manifest; nothing to prune"
fi

sudo install -d -m 0755 "$manifest_dir"
sudo install -m 0644 "$new_manifest" "$manifest"

# ---------------------------------------------------------------------------
# Refresh the system state that the freshly installed files declare. Without
# this the install only takes full effect after a reboot.
# ---------------------------------------------------------------------------
log "Refreshing system state"
run_if() {
    if command -v "$1" > /dev/null; then
        echo "  $*"
        sudo "$@" || warn "$1 failed"
    fi
}

# Apply only the sysusers.d/tmpfiles.d fragments this build installed. Calling
# systemd-sysusers or systemd-tmpfiles with no arguments reprocesses every
# fragment on the system, which reports unrelated conflicts between other
# distro packages and gives this script the blame for them.
apply_fragments() {
    local tool="$1" subdir="$2"
    shift 2
    command -v "$tool" > /dev/null || return 0
    [[ -d $stage_dir$subdir ]] || return 0

    local -a files=()
    while IFS= read -r file; do
        files+=("$file")
    done < <(
        find "$stage_dir$subdir" -maxdepth 1 -type f -name '*.conf' -printf '%p\n' |
            sed "s|^${stage_dir}||" | LC_ALL=C sort
    )
    ((${#files[@]})) || return 0

    echo "  $tool $* ${files[*]}"
    sudo "$tool" "$@" "${files[@]}" || warn "$tool failed"
}

apply_fragments systemd-sysusers /usr/lib/sysusers.d
apply_fragments systemd-tmpfiles /usr/lib/tmpfiles.d --create
run_if systemctl daemon-reload
run_if udevadm control --reload
run_if update-desktop-database /usr/share/applications
run_if gtk-update-icon-cache -f -t /usr/share/icons/Cosmic
run_if gtk-update-icon-cache -f -t /usr/share/icons/hicolor
run_if glib-compile-schemas /usr/share/glib-2.0/schemas
run_if dconf update

check_greetd_pam
sync_greeter_keyboard_config
enable_greeter_daemon

log "Done. Log out and back in (or reboot) to run the new session."
