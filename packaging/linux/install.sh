#!/bin/bash
# Installs Catflap for one person on Linux, without root: the catflap executable, libtailcat
# and the Swift runtime libraries it was linked against, all in PREFIX/lib/catflap, so the
# installed build runs with the source checkout gone and no library path set. Also the
# desktop entry (the GlobalShortcuts portal finds the app by it), the icons, and the
# autostart entry that starts the agent at login.
#
#   packaging/linux/install.sh [--prefix DIR] [--binary PATH | --configuration NAME] [--no-autostart]
#   packaging/linux/install.sh --uninstall [--prefix DIR]
#
#   --prefix DIR     where to install (default: PREFIX or ~/.local)
#   --destdir DIR    stage a system package under DIR with --prefix /usr --binary PATH
#   --list           print the system payload paths for --prefix /usr --binary PATH
#   --binary PATH    install this catflap executable instead of building a release one
#   --configuration NAME  the swift build configuration when building (default: release)
#   --no-autostart   do not start Catflap at login (it can be switched on in Settings)
#   --uninstall      remove what an install put in PREFIX, and the autostart entry and Dolphin's
#                    "Send with Catflap" menu when they are PREFIX's own; the data folder
#                    (history, keys) is left alone
#
# The autostart entry and the Dolphin menu go under $XDG_CONFIG_HOME and $XDG_DATA_HOME.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
here="$root/packaging/linux"
app="io.github.yigityazicilar.Catflap"
prefix="${PREFIX:-$HOME/.local}"
binary=""
configuration="release"
autostart=1
uninstall=0
destdir="${DESTDIR:-}"
list=0

while (($#)); do
    case "$1" in
        --prefix) prefix="$2"; shift 2 ;;
        --destdir) destdir="$2"; shift 2 ;;
        --list) list=1; shift ;;
        --binary) binary="$2"; shift 2 ;;
        --configuration) configuration="$2"; shift 2 ;;
        --no-autostart) autostart=0; shift ;;
        --uninstall) uninstall=1; shift ;;
        *) echo "usage: install.sh [--prefix DIR] [--binary PATH] [--configuration NAME] [--no-autostart] | --uninstall [--prefix DIR]" >&2; exit 64 ;;
    esac
done

# The manifest is tab/newline delimited. Refuse ambiguous executable/prefix
# spellings rather than installing a different path. Action engines interpret
# percent tokens differently, so per-user executable prefixes containing % are
# explicitly unsupported (selected filenames may contain literal percent).
for value in "$prefix" "$binary" "$destdir"; do
    if [[ "$value" == *$'\n'* || "$value" == *$'\r'* || "$value" == *$'\t'* ]]; then
        echo 'install.sh: paths containing line separators or tabs are unsupported' >&2; exit 64
    fi
done
if [[ -z "$destdir" && "$list" == 0 && "$prefix" == *%* ]]; then
    echo 'install.sh: per-user prefixes containing percent are unsupported by the action formats' >&2; exit 64
fi

# Resolve without creating directories. NUL termination preserves trailing
# newlines so command substitution cannot erase a forbidden path component.
normalize_path() {
    IFS= read -r -d '' normalized < <(realpath -mz -- "$1") || {
        echo 'install.sh: cannot resolve installation path' >&2; return 64;
    }
    if [[ "$normalized" == *$'\n'* || "$normalized" == *$'\r'* || "$normalized" == *$'\t'* ]]; then
        echo 'install.sh: paths containing line separators or tabs are unsupported' >&2; return 64
    fi
}
if [[ -n "$binary" ]]; then normalize_path "$binary"; binary="$normalized"; fi
if [[ -n "$destdir" ]]; then normalize_path "$destdir"; destdir="$normalized"; fi

# This is the payload manifest for both per-user and system installs. Additional
# file-manager drop-ins belong here, not in individual package recipes.
payload() {
    printf '%s\t%s\n' "$binary" 'lib/catflap/catflap'
    printf '%s\t%s\n' "$root/build/lib/libtailcat.so" 'lib/catflap/libtailcat.so'
    local swift_core runtime path
    swift_core="$(ldd "$binary" | awk '$1 == "libswiftCore.so" { print $3 }')"
    if [[ -n "$swift_core" ]]; then
        runtime="$(dirname "$(readlink -f "$swift_core")")"
        while read -r path; do
            if [[ -f "$path" && "$(dirname "$(readlink -f "$path")")" == "$runtime" ]]; then
                printf '%s\tlib/catflap/%s\n' "$(readlink -f "$path")" "$(basename "$path")"
            fi
        done < <(ldd "$binary" | awk '$2 == "=>" { print $3 }')
    fi
    printf '%s\tshare/applications/%s.desktop\n' "$here/$app.desktop" "$app"
    for path in "$here/icons/$app.svg" "$here"/icons/"$app"-*-symbolic.svg; do
        printf '%s\tshare/icons/hicolor/scalable/apps/%s\n' "$path" "$(basename "$path")"
    done
    printf '%s\t%s\n' "$here/filemanagers/thunar-catflap.desktop" 'share/Thunar/sendto/catflap.desktop'
    printf '%s\t%s\n' "$here/filemanagers/catflap.nemo_action" 'share/nemo/actions/catflap.nemo_action'
    printf '%s\t%s\n' "$here/filemanagers/caja-catflap.desktop" 'share/file-manager/actions/catflap.desktop'
}

if [[ -n "$destdir" || "$list" == 1 ]]; then
    [[ "$prefix" == /usr && -x "$binary" ]] || { echo 'System staging requires --prefix /usr --binary PATH' >&2; exit 64; }
    if ((list)); then
        payload | while IFS=$'\t' read -r source target; do printf '%s/%s\n' "$prefix" "$target"; done
        printf '%s/bin/catflap\n' "$prefix"
    else
        while IFS=$'\t' read -r source target; do
            install -Dm644 "$source" "$destdir$prefix/$target"
        done < <(payload)
        chmod 755 "$destdir$prefix/lib/catflap/catflap"
        install -Dm755 "$root/scripts/package/launcher" "$destdir$prefix/bin/catflap"
    fi
    exit 0
fi

normalize_path "$prefix"
prefix="$normalized"
# Existing bin/lib symlinks can introduce forbidden components too. Check both
# the command path and the installed image path before the first payload write.
for value in "$prefix" "$prefix/bin/catflap" "$prefix/lib/catflap/catflap"; do
    normalize_path "$value"
    if [[ "$normalized" == *%* ]]; then
        echo 'install.sh: per-user prefixes containing percent are unsupported by the action formats' >&2; exit 64
    fi
done
mkdir -p -- "$prefix"
config_home="${XDG_CONFIG_HOME:-$HOME/.config}"
data_home="${XDG_DATA_HOME:-$HOME/.local/share}"
libdir="$prefix/lib/catflap"
icons="$prefix/share/icons/hicolor/scalable/apps"

# Quote the executable, not the selection. Key-file escaping is a second layer
# after Exec argument quoting; printf avoids sed replacement metacharacters.
key_value() {
    local value="$1"
    value="${value//\\/\\\\}"
    printf '%s' "$value"
}
exec_program() {
    local value="$1"
    value="${value//\\/\\\\}"
    value="${value//\"/\\\"}"
    value="${value//\$/\\\$}"
    value="${value//\`/\\\`}"
    printf '"'; key_value "$value"; printf '"'
}
render_entry() {
    local line owner="${3:-$prefix}" quoted
    quoted="$(exec_program "$owner/bin/catflap")"
    while IFS= read -r line || [[ -n "$line" ]]; do
        case "$line" in
            'Exec=catflap '*) printf 'Exec=%s %s\n' "$quoted" "${line#Exec=catflap }" ;;
            TryExec=catflap) printf 'TryExec=%s\n' "$(key_value "$owner/bin/catflap")" ;;
            Dependencies=catflap\;) : ;; # Absolute installed executable needs no PATH lookup.
            SingleMainWindow=*) [[ "${2:-}" == autostart ]] || printf '%s\n' "$line" ;;
            *) printf '%s\n' "$line" ;;
        esac
    done < "$1"
}

# Shared XDG entries (the file-manager actions, the autostart entry and Dolphin's menu)
# are owned only while their COMPLETE bytes match what we render for an owner. A
# basename or owner comment alone is not ownership. Never follow a symlink at or below
# the data or config folder, overwrite a custom entry, or claim an old format.
#
# Those folders' own ancestors belong to the system or the person (Fedora Atomic's
# /home -> var/home, a dotfile manager's link), so they are resolved once, to the
# nearest folder that exists; a dangling link on the way refuses their entries.
# Command substitution would drop trailing LF bytes, so paths travel NUL-terminated.
action_templates=(thunar-catflap.desktop catflap.nemo_action caja-catflap.desktop)
resolved=""
resolve_root() {
    local head="$1" tail="" name
    while [[ ! -e "$head" ]]; do
        [[ ! -L "$head" && "$head" != / && "$head" != . ]] || return 1
        IFS= read -r -d '' name < <(basename -z -- "$head") || return 1
        tail="/$name$tail"
        IFS= read -r -d '' head < <(dirname -z -- "$head") || return 1
    done
    [[ -d "$head" ]] || return 1
    IFS= read -r -d '' resolved < <(realpath -z -e -- "$head") || return 1
    resolved="${resolved%/}$tail"
}
action_root=""
config_root=""
autostart_file=""
service_menu=""
if resolve_root "$data_home"; then
    action_root="$resolved"
    action_paths=("$action_root/Thunar/sendto/catflap.desktop" "$action_root/nemo/actions/catflap.nemo_action" "$action_root/file-manager/actions/catflap.desktop")
    service_menu="$action_root/kio/servicemenus/$app.desktop"
else
    echo 'install.sh: the data folder is behind a dangling link; file-manager actions and the Dolphin menu are left alone' >&2
    action_paths=()
fi
if resolve_root "$config_home"; then
    config_root="$resolved"
    autostart_file="$config_root/autostart/$app.desktop"
else
    echo 'install.sh: the config folder is behind a dangling link; the autostart entry is left alone' >&2
fi
# No symlink from the path up to its resolved root ($2, the data folder by default).
action_path_safe() {
    local path="$1" root="${2:-$action_root}"
    [[ -n "$root" ]] || return 1
    while [[ "$path" != "$root" && "$path" != / && "$path" != . ]]; do
        [[ ! -L "$path" ]] || return 1
        # dirname's newline output would lose terminal LF bytes in command
        # substitution and check a different ancestor. Preserve the exact path.
        IFS= read -r -d '' path < <(dirname -z -- "$path") || return 1
    done
}
render_action() {
    printf '# Catflap installer owner: %s\n' "$2"
    render_entry "$1" '' "$2"
}
action_matches_owner() {
    local path="$1" template="$2" owner="$3"
    [[ -f "$path" ]] && action_path_safe "$path" || return 1
    cmp -s -- "$path" <(render_action "$template" "$owner") ||
        cmp -s -- "$path" <(render_entry "$template" '' "$owner")
}
action_replaceable() {
    local path="$1" template="$2" header owner
    action_path_safe "$path" || return 1
    [[ -e "$path" ]] || return 0
    [[ -f "$path" ]] || return 1
    # Exact legacy same-prefix entries can be adopted, but foreign ones cannot.
    action_matches_owner "$path" "$template" "$prefix" && return 0
    IFS= read -r header < "$path" || return 1
    case "$header" in
        '# Catflap installer owner: /'*) owner="${header#\# Catflap installer owner: }" ;;
        *) return 1 ;;
    esac
    [[ "$owner" != *$'\n'* && "$owner" != *$'\r'* && "$owner" != *$'\t'* && "$owner" != *%* ]] || return 1
    cmp -s -- "$path" <(render_action "$template" "$owner")
}
install_actions() {
    local index path template temporary
    for index in "${!action_paths[@]}"; do
        path="${action_paths[index]}"; template="$here/filemanagers/${action_templates[index]}"
        if ! action_replaceable "$path" "$template"; then
            echo 'install.sh: preserving a customized, foreign or symlinked file-manager action' >&2
            continue
        fi
        mkdir -p -- "$(dirname -- "$path")"
        temporary="$(mktemp "$(dirname -- "$path")/.catflap.XXXXXXXX")"
        if render_action "$template" "$prefix" > "$temporary" && chmod 0644 "$temporary" && mv -fT -- "$temporary" "$path"; then
            :
        else
            rm -f -- "$temporary"
            return 1
        fi
    done
}

# The installed agent writes the autostart entry (Settings) and Dolphin's menu itself,
# naming the executable it runs as (/proc/self/exe). These mirror
# Sources/CatflapLinux/Settings/Autostart.swift and Actions/ServiceMenu.swift.
app_programs=()
set_app_programs() {
    local executable value bare
    IFS= read -r -d '' executable < <(realpath -mz -- "$1/lib/catflap/catflap") || return 1
    # DesktopEntry.quote: bare when every character is a letter, digit or one of /-_.+
    # (Swift counts any Unicode letter, so a bare spelling is also accepted when only
    # non-ASCII bytes remain), otherwise quoted for Exec and then for the key file.
    bare="$(LC_ALL=C; printf '%s' "${executable//[A-Za-z0-9\/._+-]/}" | LC_ALL=C tr -d '\200-\377')"
    value="${executable//%/%%}"
    value="${value//\\/\\\\}"
    value="${value//\"/\\\"}"
    value="${value//\$/\\\$}"
    value="${value//\`/\\\`}"
    value="\"$value\""
    app_programs=("${value//\\/\\\\}")
    [[ -n "$bare" ]] || app_programs+=("$executable")
}
render_app_autostart() {
    printf '[Desktop Entry]\nType=Application\nName=Catflap\nComment=Send text and files between your own machines\n'
    printf 'Exec=%s agent\nIcon=%s\nTerminal=false\nNoDisplay=true\nX-GNOME-Autostart-enabled=true\nX-KDE-autostart-phase=2\n' "$1" "$app"
}
render_service_menu() {
    local program="$1" index actions=""
    shift
    for ((index = 0; index < $# / 2; index++)); do actions+="device$index;"; done
    printf '[Desktop Entry]\nType=Service\nName=Send with Catflap\nMimeType=all/all;\nX-KDE-Submenu=Send with Catflap\n'
    printf 'Icon=%s\nActions=%schoose;\n' "$app" "$actions"
    for ((index = 0; $# > 0; index++)); do
        printf '\n[Desktop Action device%d]\nName=%s\nIcon=computer\nExec=%s send --to %s %%f\n' "$index" "$1" "$program" "$2"
        shift 2
    done
    printf '\n[Desktop Action choose]\nName=Choose in Catflap\xe2\x80\xa6\nIcon=%s\nExec=%s ui invoke attach %%F\n' "$app" "$program"
}
# Dolphin's menu varies with the paired devices: re-render it from the devices it
# lists with this prefix's executable and compare every byte.
service_menu_owned() {
    local program line section="" name="" device
    local -a devices=()
    [[ -n "$service_menu" && -f "$service_menu" ]] && action_path_safe "$service_menu" || return 1
    for program in "${app_programs[@]}"; do
        devices=(); section=""
        while IFS= read -r line || [[ -n "$line" ]]; do
            case "$line" in
                '[Desktop Action device'*) section=device ;;
                '['*) section="" ;;
                Name=*) [[ "$section" != device ]] || name="${line#Name=}" ;;
                Exec=*)
                    [[ "$section" == device ]] || continue
                    device="${line#"Exec=$program send --to "}"; device="${device% %f}"
                    devices+=("$name" "$device") ;;
            esac
        done < "$service_menu"
        cmp -s -- "$service_menu" <(render_service_menu "$program" "${devices[@]}") && return 0
    done
    return 1
}
render_autostart_body() {
    render_entry "$here/$app.desktop" autostart "$1"
    printf 'NoDisplay=true\nX-GNOME-Autostart-enabled=true\nX-KDE-autostart-phase=2\n'
}
render_autostart() {
    printf '# Catflap installer owner: %s\n' "$1"
    render_autostart_body "$1"
}
# This prefix owns the entry its installer wrote (marked, or unmarked from the previous
# installer) and the one its agent wrote; another prefix's marked entry is replaceable.
autostart_owned() {
    local program
    [[ -n "$autostart_file" && -f "$autostart_file" ]] && action_path_safe "$autostart_file" "$config_root" || return 1
    cmp -s -- "$autostart_file" <(render_autostart "$prefix") && return 0
    cmp -s -- "$autostart_file" <(render_autostart_body "$prefix") && return 0
    for program in "${app_programs[@]}"; do
        cmp -s -- "$autostart_file" <(render_app_autostart "$program") && return 0
    done
    return 1
}
autostart_replaceable() {
    local header owner
    [[ -n "$autostart_file" ]] && action_path_safe "$autostart_file" "$config_root" || return 1
    [[ -e "$autostart_file" ]] || return 0
    autostart_owned && return 0
    [[ -f "$autostart_file" ]] || return 1
    IFS= read -r header < "$autostart_file" || return 1
    case "$header" in
        '# Catflap installer owner: /'*) owner="${header#\# Catflap installer owner: }" ;;
        *) return 1 ;;
    esac
    [[ "$owner" != *$'\n'* && "$owner" != *$'\r'* && "$owner" != *$'\t'* && "$owner" != *%* ]] || return 1
    cmp -s -- "$autostart_file" <(render_autostart "$owner")
}
# Replace PATH ($1) with stdin through a temporary file and a rename, never through a link.
write_replacing() {
    local path="$1" temporary
    mkdir -p -- "$(dirname -- "$path")"
    temporary="$(mktemp "$(dirname -- "$path")/.catflap.XXXXXXXX")"
    if cat > "$temporary" && chmod 0644 "$temporary" && mv -fT -- "$temporary" "$path"; then
        return 0
    fi
    rm -f -- "$temporary"
    return 1
}
set_app_programs "$prefix"

if ((uninstall)); then
    # Stop the agent before uninstalling. Never signal processes by name or a
    # regex derived from a prefix: it could match another installation.
    # Ownership is decided before the executable it names is removed.
    if autostart_owned; then rm -f -- "$autostart_file"; fi
    if service_menu_owned; then rm -f -- "$service_menu"; fi
    rm -rf "$libdir"
    rm -f "$prefix/bin/catflap" "$prefix/share/applications/$app.desktop"
    rm -f "$icons/$app.svg" "$icons/$app"-*-symbolic.svg
    for index in "${!action_paths[@]}"; do
        path="${action_paths[index]}"
        if action_matches_owner "$path" "$here/filemanagers/${action_templates[index]}" "$prefix"; then
            rm -f -- "$path"
        fi
    done
    echo "Removed Catflap from $prefix. The data folder was left in place."
    exit 0
fi

if [[ -z "$binary" ]]; then
    (cd "$root" && swift build -c "$configuration" --product catflap)
    binary="$(cd "$root" && swift build -c "$configuration" --show-bin-path)/catflap"
    normalize_path "$binary"; binary="$normalized"
fi
[[ -x "$binary" ]] || { echo "install.sh: no catflap executable at $binary" >&2; exit 1; }
library="$root/build/lib/libtailcat.so"
[[ -f "$library" ]] || { echo "install.sh: run scripts/build-libtailcat.sh first" >&2; exit 1; }

mkdir -p "$libdir" "$prefix/bin" "$prefix/share/applications" "$icons"
user_target() {
    case "$1" in
        share/Thunar/*|share/nemo/*|share/file-manager/*) printf '%s/%s' "$data_home" "${1#share/}" ;;
        *) printf '%s/%s' "$prefix" "$1" ;;
    esac
}
while IFS=$'\t' read -r source target; do
    # Shared actions must pass the ownership policy before ANY write.
    case "$target" in share/Thunar/*|share/nemo/*|share/file-manager/*) continue ;; esac
    install -Dm644 "$source" "$(user_target "$target")"
done < <(payload)
chmod 755 "$libdir/catflap"
missing="$(cd "$libdir" && ldd ./catflap | awk '/not found/ { print $1 }')"
[[ -z "$missing" ]] || { echo "install.sh: libraries not found for the installed catflap: $missing" >&2; exit 1; }

ln -sfn "../lib/catflap/catflap" "$prefix/bin/catflap"

# The portal and session use the installed executable even without PREFIX/bin on PATH.
render_entry "$here/$app.desktop" | write_replacing "$prefix/share/applications/$app.desktop"
install_actions

if ((autostart)); then
    if autostart_replaceable; then
        render_autostart "$prefix" | write_replacing "$autostart_file"
    else
        echo 'install.sh: preserving a customized, foreign or symlinked autostart entry' >&2
    fi
fi

command -v update-desktop-database >/dev/null && update-desktop-database -q "$prefix/share/applications" 2>/dev/null || true
command -v gtk-update-icon-cache >/dev/null && gtk-update-icon-cache -q -t "$prefix/share/icons/hicolor" 2>/dev/null || true

echo "Installed Catflap in $prefix."
"$prefix/bin/catflap" version
