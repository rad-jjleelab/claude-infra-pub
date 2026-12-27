# shellcheck shell=bash
################################################################################
# hpc-toolkit/lib/toolkit_marker.sh — parse a project's hpc/.hpc_toolkit_version.
#
# Sourced by hpc-toolkit-sync.sh and bin/pattern-a-doctor.sh so both read the
# marker the same way (DRY). Not under bin/, so a sync never copies it into a
# project. Pure functions over a file path; no I/O beyond reading it.
#
# Two formats:
#   legacy  — one bare version line ("2026.10.26.1"). Means mode=toolkit: hpc/ is
#             a toolkit install, stamped by install.sh or a full sync.
#   kv      — KEY=VALUE lines ('#' starts a comment):
#               mode=toolkit|hand-ported      (required)
#               version=<ver>                 toolkit mode: the synced baseline
#               port_origin=<free text>       hand-ported: where the port came from
#               reconciled_against=<ver>      hand-ported: last toolkit compared to
#               reconciled_on=<YYYY-MM-DD>
#               file.<hpc-name>=toolkit@<ver>:<sha256>   byte-identical to that toolkit file
#               file.<hpc-name>=forked [upstream=...]    hand-maintained; never overwrite
#               file.<hpc-name>=declined                 toolkit file deliberately absent
#               coupled=<a>,<b>[,...]         must be synced together or not at all
#               hooks=toolkit|forked
#
# After tkm_read <marker>:
#   TKM_STATE    absent | valid | invalid     (three outcomes: absent is not "toolkit")
#   TKM_ERROR    reason when invalid
#   TKM_FORMAT   legacy | kv
#   TKM_MODE     toolkit | hand-ported        (empty unless valid)
#   TKM_VERSION  toolkit: version; hand-ported: reconciled_against
#   TKM_ORIGIN   port_origin
#   TKM_HOOKS    toolkit | forked | ""        (empty = not declared)
#   TKM_N_FORKED number of file.* entries that are forked
################################################################################

tkm_read() {
    local f="$1" line key val n=0
    TKM_STATE=absent; TKM_ERROR=""; TKM_FORMAT=""; TKM_MODE=""; TKM_VERSION=""
    TKM_ORIGIN=""; TKM_HOOKS=""; TKM_N_FORKED=0
    [ -f "$f" ] || return 0
    local body
    body=$(sed -e 's/[[:space:]]#.*$//' -e 's/^#.*$//' -e 's/[[:space:]]*$//' "$f" | grep -v '^[[:space:]]*$' || true)
    if [ -z "$body" ]; then TKM_STATE=invalid; TKM_ERROR="empty marker"; return 0; fi
    if ! printf '%s\n' "$body" | grep -q '='; then
        n=$(printf '%s\n' "$body" | wc -l | tr -d ' ')
        if [ "$n" = 1 ]; then
            TKM_STATE=valid; TKM_FORMAT=legacy; TKM_MODE=toolkit; TKM_VERSION="$body"
        else
            TKM_STATE=invalid; TKM_ERROR="legacy marker has $n lines"
        fi
        return 0
    fi
    TKM_FORMAT=kv
    while IFS= read -r line; do
        case "$line" in
            *=*) key="${line%%=*}"; val="${line#*=}" ;;
            *) TKM_STATE=invalid; TKM_ERROR="line without '=': $line"; return 0 ;;
        esac
        case "$key" in
            mode) TKM_MODE="$val" ;;
            version) [ "${TKM_MODE:-}" = hand-ported ] || TKM_VERSION="$val" ;;
            reconciled_against) TKM_VERSION="$val" ;;
            port_origin) TKM_ORIGIN="$val" ;;
            hooks) TKM_HOOKS="$val" ;;
            file.*) case "$val" in forked*) TKM_N_FORKED=$((TKM_N_FORKED + 1)) ;; esac ;;
            reconciled_on|coupled) ;;
            *) TKM_STATE=invalid; TKM_ERROR="unknown key: $key"; return 0 ;;
        esac
    done <<< "$body"
    case "$TKM_MODE" in
        toolkit|hand-ported) TKM_STATE=valid ;;
        "") TKM_STATE=invalid; TKM_ERROR="no mode= line" ;;
        *) TKM_STATE=invalid; TKM_ERROR="unknown mode: $TKM_MODE" ;;
    esac
    case "$TKM_HOOKS" in ""|toolkit|forked) ;; *) TKM_STATE=invalid; TKM_ERROR="unknown hooks: $TKM_HOOKS" ;; esac
    return 0
}

# tkm_file_state <marker> <hpc-name> → the file.<name> value, or "" when untracked.
tkm_file_state() {
    [ -f "$1" ] || return 0
    sed -e 's/[[:space:]]#.*$//' -e 's/[[:space:]]*$//' "$1" | awk -v k="file.$2=" 'index($0, k) == 1 { print substr($0, length(k) + 1); exit }'
}

# tkm_list_files <marker> → "<name>\t<value>" per file.* entry.
tkm_list_files() {
    [ -f "$1" ] || return 0
    sed -e 's/[[:space:]]#.*$//' -e 's/[[:space:]]*$//' "$1" | awk 'index($0, "file.") == 1 { s = substr($0, 6); i = index(s, "="); if (i > 1) print substr(s, 1, i - 1) "\t" substr(s, i + 1) }'
}

# tkm_coupled <marker> <hpc-name> → the other members of every coupled= group containing it.
tkm_coupled() {
    [ -f "$1" ] || return 0
    sed -e 's/[[:space:]]#.*$//' -e 's/[[:space:]]*$//' "$1" | awk -v n="$2" -F'[=,]' '
        $1 == "coupled" { hit = 0; for (i = 2; i <= NF; i++) if ($i == n) hit = 1
                          if (hit) for (i = 2; i <= NF; i++) if ($i != n && $i != "") print $i }' | sort -u
}

# tkm_sha256 <file> → hex digest (shasum on macOS, sha256sum elsewhere).
tkm_sha256() {
    if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | awk '{print $1}'
    else sha256sum "$1" | awk '{print $1}'; fi
}

# tkm_set_file <marker> <hpc-name> <value> — replace or append file.<name>=<value>, atomically.
tkm_set_file() {
    local m="$1" k="file.$2=" v="$3" tmp
    tmp="$m.tmp.$$"
    awk -v k="$k" -v v="$v" 'index($0, k) == 1 { print k v; done = 1; next } { print } END { if (!done) print k v }' "$m" > "$tmp" && mv "$tmp" "$m"
}
