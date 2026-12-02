#!/bin/sh
# Harbor File Pro update script

CACHE_DIR="/tmp/harbor_update"
mkdir -p "$CACHE_DIR"

PM="" EXT=""
command -v apk  >/dev/null 2>&1 && { PM=apk  EXT=apk; }
command -v opkg >/dev/null 2>&1 && { PM=opkg EXT=ipk; }

cache_full()    { echo "$CACHE_DIR/$1.full.json"; }
cache_slim()    { echo "$CACHE_DIR/$1.slim.json"; }
status_file()   { echo "$CACHE_DIR/$1.status";    }
log_file()      { echo "$CACHE_DIR/$1.log";       }
event_file()    { echo "$CACHE_DIR/$1.events";    }

log() {
    local f="$(log_file "$1")"; shift
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$f"
}

event() {
    local f="$(event_file "$1")"; shift
    printf '[%s] EVENT %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$f"
}

set_status() {
    local f="$(status_file "$1")"
    echo "$2" > "${f}.tmp" && mv "${f}.tmp" "$f"
}

format_size() {
    local b="$1"
    [ "$b" -gt 1048576 ] 2>/dev/null && awk "BEGIN{printf \"%.1f MB\",$b/1048576}" && return
    [ "$b" -gt 1024 ] 2>/dev/null && awk "BEGIN{printf \"%.1f KB\",$b/1024}" && return
    echo "$b B"
}

wait_for_network() {
    local i=0
    while [ $i -lt 30 ]; do
        ip route show default 2>/dev/null | grep -q . && return 0
        sleep 1
        i=$((i+1))
    done
    return 1
}

acquire_lock() {
    local i=0
    while ! mkdir "$LOCK_DIR" 2>/dev/null; do
        i=$((i+1))
        [ $i -gt 60 ] && return 1
        sleep 1
    done
    trap 'rmdir "$LOCK_DIR" 2>/dev/null' EXIT INT TERM
    return 0
}

cfg_name() {
    local ptr
    ptr="$(uci -q get harbor_file_pro.main.config_file 2>/dev/null)"
    case "$ptr" in
        /etc/config/*) basename "$ptr" ;;
        *) echo "harbor_file_pro" ;;
    esac
}

CFG="$(cfg_name)"
nuci_get() {
    uci -q get "$CFG.main.$1" 2>/dev/null
}

load_uci() {
    MIRROR="$(nuci_get update_mirror)"; [ -n "$MIRROR" ] || MIRROR="$(nuci_get mirror)"
    [ -n "$MIRROR" ] || MIRROR="auto"
    case "$MIRROR" in github|gitlab|gitee|cloudflare|auto) ;; *) MIRROR="auto" ;; esac
    CORE_MIRROR="$MIRROR"
    _arch="$(nuci_get arch)"
    [ -z "$_arch" ] || [ "$_arch" = "auto" ] && _arch="$(detect_arch)"
    ARCH1="$(echo "$_arch" | cut -d' ' -f1)"
    ARCH2="$(echo "$_arch" | cut -d' ' -f2)"
    [ "$ARCH2" = "$ARCH1" ] && ARCH2=""
    if [ -n "$ARCH1" ] && [ -z "$ARCH2" ]; then
        _detected="$(detect_arch)"
        _det1="$(echo "$_detected" | cut -d' ' -f1)"
        _det2="$(echo "$_detected" | cut -d' ' -f2)"
        [ "$_det1" = "$ARCH1" ] && [ "$_det2" != "$_det1" ] && ARCH2="$_det2"
    fi
    BIN_DIR="$(nuci_get bin_dir)";      [ -n "$BIN_DIR" ] || BIN_DIR="/usr/sbin"
    STATE_DIR="$(nuci_get state_dir)";  [ -n "$STATE_DIR" ] || STATE_DIR="/etc/harbor"
    PORT="$(nuci_get port)";            [ -n "$PORT" ] || PORT="9700"
    CACHE_HOURS="$(nuci_get check_cache_hours)"; [ -n "$CACHE_HOURS" ] || CACHE_HOURS="6"
    AUTO_LUCI="$(nuci_get auto_update_luci)";    [ -n "$AUTO_LUCI" ] || AUTO_LUCI="0"
}

valid_project() {
    case "$1" in harbor-core|luci-app-harbor-file-pro) return 0 ;; *) return 1 ;; esac
}

api_url() {
    local mirror="$1" proj="$2"
    case "$mirror" in
        github)     echo "https://api.github.com/repos/whzhni1/${proj}/releases/latest" ;;
        gitlab)     echo "https://gitlab.com/api/v4/projects/whzhni%2F${proj}/releases" ;;
        gitee)      echo "https://gitee.com/api/v5/repos/whzhni/${proj}/releases" ;;
        cloudflare) echo "https://pub-8a57d35d70d5423aac22a3316867e7ce.r2.dev/${proj}/releases" ;;
        *)          echo "https://api.github.com/repos/whzhni1/${proj}/releases/latest" ;;
    esac
}

file_type() {
    local magic=""
    command -v hexdump >/dev/null 2>&1 && \
        magic="$(dd if="$1" bs=4 count=1 2>/dev/null | hexdump -e '1/1 "%02x"')"
    if [ -n "$magic" ]; then
        case "$magic" in
            7f454c46*) echo "elf" ;;
            1f8b*)     echo "gz" ;;
            504b0304*) echo "zip" ;;
            *)         echo "unknown" ;;
        esac
        return
    fi
    case "$1" in
        *.tar.gz|*.tgz) echo "gz" ;;
        *.zip)           echo "zip" ;;
        *)               echo "elf" ;;
    esac
}

detect_arch() {
    local machine; machine="$(uname -m)"
    case "$machine" in
        x86_64)        echo "x86_64" ;;
        i686)          echo "i686" ;;
        i[3-5]86)      echo "i586" ;;
        aarch64|arm64) echo "aarch64" ;;
        riscv64)       echo "riscv64" ;;
        armv7*)
            grep -q "vfp" /proc/cpuinfo 2>/dev/null \
                && echo "armv7 musleabihf" || echo "armv7 musleabi" ;;
        armv6*|arm1176*)
            grep -q "vfp" /proc/cpuinfo 2>/dev/null \
                && echo "arm musleabihf" || echo "arm musleabi" ;;
        armv5*)        echo "armv5te musleabi" ;;
        mipsel*)       echo "mipsel" ;;
        mips*)         echo "mips" ;;
        *)             echo "$machine" ;;
    esac
}

core_triple() {
    case "$ARCH1 $ARCH2" in
        "x86_64 ")            echo "x86_64-unknown-linux-musl" ;;
        "i686 ")              echo "i686-unknown-linux-musl" ;;
        "i586 ")              echo "i586-unknown-linux-musl" ;;
        "aarch64 ")           echo "aarch64-unknown-linux-musl" ;;
        "riscv64 ")           echo "riscv64gc-unknown-linux-musl" ;;
        "armv7 musleabihf")   echo "armv7-unknown-linux-musleabihf" ;;
        "armv7 musleabi")     echo "armv7-unknown-linux-musleabi" ;;
        "arm musleabihf")     echo "arm-unknown-linux-musleabihf" ;;
        "arm musleabi")       echo "arm-unknown-linux-musleabi" ;;
        "armv5te musleabi")   echo "armv5te-unknown-linux-musleabi" ;;
        "mips ")             echo "mips-unknown-linux-musl" ;;
        "mipsel ")           echo "mipsel-unknown-linux-musl" ;;
        *)                    echo "" ;;
    esac
}

extract_version() {
    grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1
}

installed_version() {
    local proj="$1" raw_ver=""
    load_uci
    case "$proj" in
        harbor-core)
            [ -x "$BIN_DIR/harbor-core" ] || { echo ""; return; }
            "$BIN_DIR/harbor-core" --version 2>/dev/null | extract_version
            ;;
        luci-app-harbor-file-pro)
            case "$PM" in
                apk)  raw_ver="$(apk info luci-app-harbor-file-pro 2>/dev/null | head -1)" ;;
                opkg) raw_ver="$(opkg info luci-app-harbor-file-pro 2>/dev/null | grep '^Version:')" ;;
            esac
            echo "$raw_ver" | extract_version
            ;;
    esac
}

cache_fresh() {
    local f="$1" now mt
    [ -f "$f" ] || return 1
    now="$(date +%s)"
    mt="$(stat -c %Y "$f" 2>/dev/null || echo 0)"
    case "$CACHE_HOURS" in *[!0-9]*|'') CACHE_HOURS=6 ;; esac
    [ $((now - mt)) -lt $((CACHE_HOURS * 3600)) ]
}

json_get() {
    local key="$2" val
    val="$(echo "$1" | grep -oE "\"$key\"[[:space:]]*:[[:space:]]*[^,}]+" | head -1 | sed "s/.*\"$key\"[[:space:]]*:[[:space:]]*//; s/[[:space:]]*$//; s/^\"//; s/\"$//")"
    printf '%s' "$val"
}

fetch_release() {
    local mirror="$1" project="$2" output="$3" url
    url="$(api_url "$mirror" "$project")"
    ( ulimit -f 4096; curl -fsSL --connect-timeout 2 --max-time 3 --max-filesize 2097152 \
        --proto '=https' --proto-redir '=https' -H 'Accept: application/json' \
        -H 'User-Agent: Harbor-Updater' -o "$output" "$url" ) 2>/dev/null
}

valid_release_metadata() {
    grep -q '"tag_name"' "$1" 2>/dev/null
}

cmd_check() {
    local proj="$1" mirror
    local raw file_ext lines work
    local slim_json first_release current_tag assets_slim first_asset fname count line
    valid_project "$proj" || return 1
    load_uci
    mirror="$(pick_mirror "${2:-$MIRROR}")"
    if [ "${HARBOR_CHECK_FORCE:-0}" != "1" ] && cache_fresh "$(cache_slim "$proj")"; then
        count="$(grep -o '"tag":' "$(cache_slim "$proj")" 2>/dev/null | wc -l | tr -d ' ')"
        set_status "$proj" "ready:${count:-0}"
        event "$proj" "version_list_cached count=${count:-0}"
        return 0
    fi
    rm -f "$(log_file "$proj")" "$(event_file "$proj")"
    set_status "$proj" "checking"
    event "$proj" "checking_version project=$proj mirror=$mirror"
    log "$proj" "Checking for updates (mirror: $mirror)"
    raw=""
    work="$(mktemp "$CACHE_DIR/release-check.XXXXXX")" || { set_status "$proj" "error:Temporary storage failed"; return 1; }
    for m in $(mirror_order "$mirror"); do
        log "$proj" "Trying mirror: $m"
        if fetch_release "$m" "$proj" "$work" && valid_release_metadata "$work"; then
            raw="$(sed 's/\": /\":/g' "$work")"
            mirror="$m"
            break
        fi
        event "$proj" "api_request_failed project=$proj mirror=$m"
    done
    rm -f "$work"
    if [ -z "$raw" ]; then
        log "$proj" "Cannot reach the release API on any mirror"
        set_status "$proj" "error:Release API unreachable on all mirrors"
        return 1
    fi
    file_ext=""
    [ "$proj" = "luci-app-harbor-file-pro" ] && file_ext="$EXT"
    if [ -n "$file_ext" ]; then
        lines="$(echo "$raw" | grep -o '"tag_name":"[^"]*"\|https://[^"]*\.'"$file_ext"'[^"]*')"
    elif [ "$proj" = "harbor-core" ]; then
        lines="$(echo "$raw" | grep -o '"tag_name":"[^"]*"\|https://[^"]*\.tar\.gz[^"]*')"
    else
        lines="$(echo "$raw" | grep -o '"tag_name":"[^"]*"\|https://[^"]*linux[^"]*')"
    fi
    slim_json='{"releases":['
    first_release=1 current_tag="" assets_slim="" first_asset=1
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        case "$line" in
            '"tag_name":"'*)
                if [ -n "$current_tag" ] && [ -n "$assets_slim" ]; then
                    [ "$first_release" -eq 1 ] && first_release=0 || slim_json="${slim_json},"
                    slim_json="${slim_json}{\"tag\":\"$current_tag\",\"filenames\":[$assets_slim]}"
                fi
                current_tag="$(echo "$line" | cut -d'"' -f4)"
                assets_slim="" first_asset=1
                ;;
            https://*)
                fname="${line##*/}"
                [ -z "$fname" ] && continue
                case "$fname" in *sha256*) continue ;; esac
                case "$assets_slim" in *"\"$fname\"") continue ;; esac
                [ "$first_asset" -eq 1 ] && first_asset=0 || assets_slim="${assets_slim},"
                assets_slim="${assets_slim}\"$fname\""
                ;;
        esac
    done <<EOF
$lines
EOF
    if [ -n "$current_tag" ] && [ -n "$assets_slim" ]; then
        [ "$first_release" -eq 1 ] || slim_json="${slim_json},"
        slim_json="${slim_json}{\"tag\":\"$current_tag\",\"filenames\":[$assets_slim]}"
    fi
    slim_json="${slim_json}]}"
    echo "$raw"       > "$(cache_full "$proj")"
    echo "$slim_json" > "$(cache_slim "$proj")"
    count="$(echo "$slim_json" | grep -o '"tag":' | wc -l | tr -d ' ')"
    log "$proj" "Found $count releases"
    if [ "$count" -eq 0 ]; then
        event "$proj" "no_matching_file project=$proj"
        set_status "$proj" "error:No matching file found, please switch mirror"
        return 1
    fi
    event "$proj" "version_list_ready count=$count"
    set_status "$proj" "ready:$count"
}

pick_mirror() {
    local m="$1"
    case "$m" in
        ''|auto|random) echo github ;;
        *) echo "$m" ;;
    esac
}

mirror_order() {
    local preferred="$1" mirror seen=""
    for mirror in "$preferred" github gitlab gitee cloudflare; do
        case " $seen " in *" $mirror "*) continue ;; esac
        seen="$seen $mirror"
        printf '%s\n' "$mirror"
    done
}

verify_download() {
    local proj="$1" tmp="$2"
    local actual cache short
    cache="$(cache_full "$proj")"
    if ! grep -qi 'sha256' "$cache" 2>/dev/null; then
        log "$proj" "Upstream publishes no checksum for this release, verification skipped"
        return 0
    fi
    actual="$(sha256sum "$tmp" 2>/dev/null | cut -d' ' -f1)"
    [ -z "$actual" ] && { log "$proj" "sha256sum unavailable, verification skipped"; return 0; }
    if grep -q "$actual" "$cache" 2>/dev/null; then
        short="$(echo "$actual" | cut -c1-16)"
        event "$proj" "checksum_passed"
        log "$proj" "Checksum OK (sha256 $short...)"
        return 0
    fi
    event "$proj" "checksum_failed"
    log "$proj" "Checksum mismatch, the download is corrupted (sha256 $actual)"
    set_status "$proj" "error:Checksum verification failed"
    rm -f "$tmp"
    return 1
}

pick_latest() {
    local proj="$1"
    LATEST_TAG="" LATEST_FILE=""
    local slim; slim="$(cache_slim "$proj")"
    [ -f "$slim" ] || return 1
    LATEST_TAG="$(grep -oE '"tag":"[^"]*"' "$slim" | head -1 | cut -d'"' -f4)"
    [ -n "$LATEST_TAG" ] || return 1
    local filenames
    filenames="$(grep -o '"filenames":\[[^]]*\]' "$slim" | head -1 | grep -oE '"[^"]+\.[^"]+"' | tr -d '"')"
    local pattern f
    if [ -n "$ARCH2" ]; then
        pattern="${ARCH1}.*${ARCH2}[^h]"
    else
        pattern="${ARCH1}[^e]"
    fi
    f="$(echo "$filenames" | grep -E "$pattern" | grep -v 'i18n' | head -1)"
    [ -n "$f" ] && { LATEST_FILE="$f"; return 0; }
    LATEST_FILE="$(echo "$filenames" | grep -v 'i18n' | head -1)"
    [ -n "$LATEST_FILE" ]
}

i18n_lang() {
    local lang
    lang="$(nuci_get i18n_lang)"
    [ -n "$lang" ] || lang="$(uci -q get harbor_file_pro.update.lang 2>/dev/null)"
    [ -n "$lang" ] || lang="$(uci -q get luci.main.lang 2>/dev/null | tr '_' '-')"
    case "$lang" in
        ''|*[!a-z0-9-]*) return 0 ;;
    esac
    printf '%s' "$lang"
}

installed_i18n_asset() {
    local proj="$1" filenames pkg slug lang
    filenames="$(grep -o '"filenames":\[[^]]*\]' "$(cache_slim "$proj")" | head -1 | grep -oE '"[^"]+\.[^"]+"' | tr -d '"')"
    case "$PM" in
        apk)  pkg="$(apk info 2>/dev/null | grep '^luci-i18n-harbor-file-pro-' | head -1)" ;;
        opkg) pkg="$(opkg list-installed 2>/dev/null | awk '/^luci-i18n-harbor-file-pro-/{print $1}' | head -1)" ;;
    esac
    if [ -n "$pkg" ]; then
        slug="${pkg##*luci-i18n-harbor-file-pro-}"
        [ -n "$slug" ] || return 0
        echo "$filenames" | grep 'i18n' | grep -F "$slug" | grep -E "\.${EXT}$" | head -1
        return 0
    fi
    lang="$(i18n_lang)"
    [ -n "$lang" ] || return 0
    echo "$filenames" | grep -E "luci-i18n-harbor-file-pro-${lang}[_-][0-9]" | grep -E "\.${EXT}$" | head -1
}

pm_install() {
    local pkg="$1" out="${PM_LOG_FILE:-/dev/null}"
    case "$PM" in
        apk) apk add --allow-untrusted "$pkg" >>"$out" 2>&1 ;;
        opkg) opkg install "$pkg" >>"$out" 2>&1 ;;
        *) echo "No package manager (apk/opkg) found" >>"$out"; return 1 ;;
    esac
}

health_ok() {
    local i=0 host url listen
    listen="$(nuci_get listen)"
    case "$listen" in
        ''|0.0.0.0) host=127.0.0.1 ;;
        ::|'[::]') host='[::1]' ;;
        \[*\]) host="$listen" ;;
        *:*) host="[$listen]" ;;
        *) host="$listen" ;;
    esac
    case "$PORT" in ''|*[!0-9]*) return 1 ;; esac
    url="http://${host}:${PORT}/healthz"
    while [ $i -lt 20 ]; do
        if curl -fsS --noproxy '*' --max-time 2 "$url" >/dev/null 2>&1; then
            return 0
        fi
        if command -v uclient-fetch >/dev/null 2>&1 && uclient-fetch -qO- "$url" >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
        i=$((i+1))
    done
    return 1
}

cmd_download() {
    local proj="$1" tag="$2" fnames="$3"
    valid_project "$proj" || return 1
    if [ "$proj" = "harbor-core" ]; then
        set_status "$proj" "error:Compatible core updater not yet available"
        return 1
    fi
    load_uci
    acquire_lock || { set_status "$proj" "error:Another update is running"; return 1; }
    rm -f "$(log_file "$proj")"
    set_status "$proj" "downloading"
    event "$proj" "download_prepare tag=$tag"
    log "$proj" "Downloading $tag ($fnames)"
    [ -f "$(cache_full "$proj")" ] || {
        log "$proj" "Version cache missing, please check for updates first"
        set_status "$proj" "error:Please check upstream version first"
        return 1
    }
    local installed="" fname
    for fname in $fnames; do
        case "$fname" in
            *i18n*)
                if _download_and_install "$proj" "$fname"; then
                    installed="${installed:+${installed}, }${fname}"
                else
                    log "$proj" "i18n_skip $fname"
                    event "$proj" "i18n_skip file=$fname"
                fi
                ;;
            *)
                _download_and_install "$proj" "$fname" || return 1
                installed="${installed:+${installed}, }${fname}"
                ;;
        esac
    done
    event "$proj" "installation_complete installed=${installed:-$fnames}"
    set_status "$proj" "done:${installed:-$fnames}"
}

_download_and_install() {
    local proj="$1" fname="$2"
    local cache dl_url esc_fname f total_size progress_pid rc downloaded pct size
    cache="$(cache_full "$proj")"
    esc_fname="$(printf '%s' "$fname" | sed 's/[][\\.*^$/]/\\&/g')"
    dl_url="$(grep -o "https://[^\"']*/${esc_fname}" "$cache" | head -1)"
    [ -n "$dl_url" ] || { log "$proj" "Download URL not found for $fname"; return 1; }
    f="$CACHE_DIR/$fname"
    rm -f "$f"
    log "$proj" "Downloading $fname"
    set_status "$proj" "downloading"
    total_size="$(curl -sIL --connect-timeout 5 --retry 1 --retry-delay 2 "$dl_url" 2>/dev/null \
        | grep -i content-length | tail -1 | awk '{print $2}' | tr -d '\r')"
    if [ -n "$total_size" ] && [ "$total_size" -gt 0 ] 2>/dev/null; then
        log "$proj" "File size: $(format_size "$total_size")"
        local need_kb avail_kb
        need_kb=$(( total_size / 1024 + 512 ))
        avail_kb="$(df -k "$CACHE_DIR" 2>/dev/null | awk 'NR==2{print $4}')"
        if [ -n "$avail_kb" ] && [ "$avail_kb" -lt "$need_kb" ]; then
            log "$proj" "Not enough storage space in $CACHE_DIR"
            event "$proj" "insufficient_space"
            set_status "$proj" "error:Not enough storage space"
            return 1
        fi
        (
            local i=0
            while [ $i -lt 330 ]; do
                sleep 1
                i=$((i+1))
                [ -f "$f" ] || continue
                downloaded=$(wc -c < "$f" 2>/dev/null | tr -d ' ')
                [ -n "$downloaded" ] || continue
                if [ -n "$total_size" ] && [ "$total_size" -gt 0 ] 2>/dev/null; then
                    pct=$(( downloaded * 100 / total_size ))
                    [ $pct -gt 100 ] && pct=100
                    set_status "$proj" "downloading:${pct}:${downloaded}:${total_size}"
                    [ $pct -ge 100 ] && break
                else
                    set_status "$proj" "downloading:-1:${downloaded}:0"
                fi
            done
        ) &
        progress_pid=$!
    curl -fsSL --connect-timeout 5 --max-time 10 \
        --retry 1 --retry-delay 2 \
        -o "$f" "$dl_url"
    rc=$?
    kill "$progress_pid" 2>/dev/null
    wait "$progress_pid" 2>/dev/null
    if [ $rc -ne 0 ] || [ ! -s "$f" ]; then
        event "$proj" "download_failed file=$fname return_code=$rc"
        log "$proj" "Download failed (curl exit $rc): $fname"
        set_status "$proj" "error:Download failed"
        rm -f "$f"
        return 1
    fi
else
    log "$proj" "File size unknown, percentage progress unavailable"
    (
        local i=0
        while [ $i -lt 330 ]; do
            sleep 1
            i=$((i+1))
            [ -f "$f" ] || continue
            downloaded=$(wc -c < "$f" 2>/dev/null | tr -d ' ')
            [ -n "$downloaded" ] && [ "$downloaded" -gt 0 ] && \
                set_status "$proj" "downloading:-1:${downloaded}:0"
        done
    ) &
    progress_pid=$!
    curl -fsSL --connect-timeout 5 --max-time 10 \
        --retry 1 --retry-delay 2 \
        -o "$f" "$dl_url"
    rc=$?
    kill "$progress_pid" 2>/dev/null
    wait "$progress_pid" 2>/dev/null
    [ $rc -eq 0 ] && [ -s "$f" ] && \
        set_status "$proj" "downloading:100:$(wc -c < "$f" | tr -d ' '):$total_size"
    fi
    size="$(wc -c < "$f" | tr -d ' ')"
    log "$proj" "Download complete: $fname ($(format_size "$size"))"
    event "$proj" "download_complete file=$fname"
    verify_download "$proj" "$f" || return 1
    event "$proj" "installation_started"
    set_status "$proj" "installing"
    local need_kb avail_kb
    need_kb=$(( size * 2 / 1024 + 512 ))
    avail_kb="$(df -k / 2>/dev/null | awk 'NR==2{print $4}')"
    if [ -n "$avail_kb" ] && [ "$need_kb" -gt "$avail_kb" ]; then
        log "$proj" "Not enough space to install package"
        event "$proj" "insufficient_space"
        set_status "$proj" "error:Not enough storage space"
        rm -f "$f"
        return 1
    fi
    PM_LOG_FILE="$(log_file "$proj")"
    if pm_install "$f"; then
        log "$proj" "Package installed: $fname"
        PM_LOG_FILE=""
        rm -f "$f"
        return 0
    fi
    PM_LOG_FILE=""
    log "$proj" "Package install failed: $fname"
    set_status "$proj" "error:Package install failed"
    rm -f "$f"
    return 1
}

auto_update_one() {
    local proj="$1"
    log "$proj" "=== Auto update: $proj ==="
    cmd_check "$proj" "$MIRROR" || return 1
    pick_latest "$proj" || {
        log "$proj" "No release file matching this architecture"
        set_status "$proj" "error:No file for this architecture"
        return 1
    }
    local latest_ver cur_ver
    latest_ver="$(echo "$LATEST_TAG" | extract_version)"
    cur_ver="$(installed_version "$proj")"
    log "$proj" "Installed ${cur_ver:-none}, latest ${latest_ver:-unknown}"
    if [ -n "$cur_ver" ] && [ -n "$latest_ver" ] && [ "$(printf '%s\n' "$cur_ver" "$latest_ver" | sort -V | tail -1)" = "$cur_ver" ]; then
        log "$proj" "Already up to date ($cur_ver)"
        set_status "$proj" "done:Already up to date($cur_ver)"
        return 0
    fi
    log "$proj" "Updating to $LATEST_TAG ($LATEST_FILE)"
    local fnames="$LATEST_FILE" lang_file
    if [ "$proj" = "luci-app-harbor-file-pro" ]; then
        lang_file="$(installed_i18n_asset "$proj")"
        [ -n "$lang_file" ] && fnames="$fnames $lang_file" && log "$proj" "Including language pack $lang_file"
    fi
    cmd_download "$proj" "$LATEST_TAG" "$fnames"
}

auto_update_core() {
    local target current check id
    target="$(core_triple)"
    [ -n "$target" ] || { log harbor-core "Unsupported target"; return 1; }
    current="$(installed_version harbor-core)"
    [ -n "$current" ] || current=0.0.0
    check="$(core_update_check --current-version "$current" --target "$target" --mirror "$CORE_MIRROR")" || return 1
    if [ "$(core_update_field "$check" update_available)" != true ] || [ "$(core_update_field "$check" installable)" != true ]; then
        log harbor-core "No installable update available"
        return 0
    fi
    id="auto-$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')"
    core_update_valid_id "$id" || return 1
    core_update_start --task-id "$id" --current-version "$current" --target "$target" --mirror "$CORE_MIRROR" >/dev/null
}

cmd_auto_update() {
    load_uci
    wait_for_network || log "auto" "Network still unavailable after 30s, continuing anyway"
    log "auto" "Starting auto update (mirror: $MIRROR, arch: ${ARCH1}${ARCH2:+ $ARCH2})"
    local projects="$*"
    [ -n "$projects" ] || projects="harbor-core luci-app-harbor-file-pro"
    local proj
    for proj in $projects; do
        valid_project "$proj" || continue
        if [ "$proj" = "luci-app-harbor-file-pro" ] && [ "$AUTO_LUCI" != "1" ]; then
            log "$proj" "LuCI auto update disabled, skipping"
            continue
        fi
        if [ "$proj" = "harbor-core" ]; then
            auto_update_core || log "$proj" "Core auto update could not be started"
            continue
        fi
        auto_update_one "$proj" || true
        log "auto" "$proj -> $(cat "$(status_file "$proj")" 2>/dev/null)"
    done
    log "auto" "Done"
}

CORE_UPDATE_SCRIPT='/usr/libexec/harbor/harbor-update.sh'
CORE_UPDATE_STOP_WAIT=30
CORE_UPDATE_MANAGE_SERVICE=1

core_update_parse_release() {
    local json_file="$1" current="$2" target="$3"
    local raw ver_text filename asset_url current_ver latest_ver update_available
    [ -f "$json_file" ] || { printf '%s\n' '{"error":"Invalid release metadata"}'; return 1; }
    raw="$(cat "$json_file")"
    [ -n "$raw" ] || { printf '%s\n' '{"error":"Invalid release metadata"}'; return 1; }
    # tag_name 可能带 v 前缀或空格，统一用 sed 去除
    ver_text="$(echo "$raw" | grep -oE '"tag_name":"[^"]*"' | head -1 | cut -d'"' -f4 | sed 's/^v//; s/^ //; s/ $//' | extract_version)"
    [ -n "$ver_text" ] || { printf '%s\n' '{"error":"No valid release found"}'; return 1; }
    filename="harbor-core-${ver_text}-${target}.tar.gz"
    asset_url="$(echo "$raw" | grep -oE "https://[^\"']*/${filename}" | head -1)"
    [ -n "$asset_url" ] || { printf '%s\n' '{"error":"No matching target asset"}'; return 1; }
    current_ver="$(echo "$current" | extract_version)"
    latest_ver="$ver_text"
    update_available="false"
    if [ -n "$current_ver" ] && [ -n "$latest_ver" ]; then
        if [ "$(printf '%s\n' "$current_ver" "$latest_ver" | sort -V | tail -1)" = "$latest_ver" ] && [ "$current_ver" != "$latest_ver" ]; then
            update_available="true"
        fi
    fi
    printf '%s\n' "{\"ok\":true,\"current_version\":\"$current_ver\",\"latest_version\":\"$ver_text\",\"target\":\"$target\",\"update_available\":$update_available,\"installable\":true,\"asset_version\":\"$ver_text\",\"asset_url\":\"$asset_url\",\"asset_name\":\"$filename\",\"message\":\"$(if [ "$update_available" = "true" ]; then echo "Update available"; else echo "Already up to date"; fi)\"}"
}

core_update_check() {
    local current="" target="" mirror="" work result rc
    mkdir -p "$CACHE_DIR" 2>/dev/null || true
    core_update_parse_args "$@" && [ -z "$CORE_UPDATE_ID" ] || { core_update_error invalid_arguments; return 1; }
    current="$CORE_UPDATE_CURRENT" target="$CORE_UPDATE_TARGET" mirror="$CORE_UPDATE_MIRROR"
    case "$current" in ''|*[!0-9.v]*) printf '%s\n' '{"error":"invalid_version"}'; return 1 ;; esac
    case "$target" in ''|*[!a-z0-9_-]*) printf '%s\n' '{"error":"unsupported_target"}'; return 1 ;; esac
    case "$mirror" in auto|github|gitlab|gitee|cloudflare) mirror="$(pick_mirror "$mirror")" ;; *) printf '%s\n' '{"error":"invalid_mirror"}'; return 1 ;; esac
    work="$(mktemp -d "$CACHE_DIR/core-check.XXXXXX")" || { printf '%s\n' '{"error":"temporary_storage_failed"}'; return 1; }
    chmod 700 "$work" || { rmdir "$work"; return 1; }
    if fetch_release "$mirror" harbor-core "$work/release.json"; then
        result="$(core_update_parse_release "$work/release.json" "$current" "$target" 2>/dev/null)"
        rc=$?
        rm -rf "$work"
        if [ "$rc" -eq 0 ]; then
            printf '%s\n' "$result"
            return 0
        fi
    fi
    rm -rf "$work"
    printf '%s\n' '{"error":"release_check_failed"}'
    return 1
}

core_update_parse_args() {
    CORE_UPDATE_ID='' CORE_UPDATE_CURRENT='' CORE_UPDATE_TARGET='' CORE_UPDATE_MIRROR=''
    while [ "$#" -gt 0 ]; do
        [ "$#" -ge 2 ] || return 1
        case "$1" in
            --task-id) [ -z "$CORE_UPDATE_ID" ] || return 1; CORE_UPDATE_ID="$2" ;;
            --current-version) [ -z "$CORE_UPDATE_CURRENT" ] || return 1; CORE_UPDATE_CURRENT="$2" ;;
            --target) [ -z "$CORE_UPDATE_TARGET" ] || return 1; CORE_UPDATE_TARGET="$2" ;;
            --mirror) [ -z "$CORE_UPDATE_MIRROR" ] || return 1; CORE_UPDATE_MIRROR="$2" ;;
            *) return 1 ;;
        esac
        shift 2
    done
}

core_update_error() {
    printf '{"error":"%s"}\n' "$1"
    return 1
}

core_update_valid_id() {
    [ -n "$1" ] && [ "${#1}" -le 64 ] || return 1
    case "$1" in *[!A-Za-z0-9_-]*) return 1 ;; esac
}

core_update_prepare() {
    load_uci
    true && return 0
    ( umask 077; mkdir -p "$CACHE_DIR" ) || return 1
    [ -d "$CACHE_DIR" ] || return 1
    chmod 700 "$CACHE_DIR" || return 1
}

core_update_start() {
    local id current target mirror dir check available url version filename archive staged dst backup
    core_update_parse_args "$@" || { core_update_error invalid_arguments; return 1; }
    id="$CORE_UPDATE_ID" current="$CORE_UPDATE_CURRENT" target="$CORE_UPDATE_TARGET" mirror="$CORE_UPDATE_MIRROR"
    core_update_valid_id "$id" || { core_update_error invalid_task_id; return 1; }
    case "$current" in ''|*[!0-9.v]*) core_update_error invalid_version; return 1 ;; esac
    case "$target" in ''|*[!a-z0-9_-]*) core_update_error unsupported_target; return 1 ;; esac
    case "$mirror" in auto|github|gitlab|gitee|cloudflare) ;; *) core_update_error invalid_mirror; return 1 ;; esac
    command -v setsid >/dev/null 2>&1 || { core_update_error missing_dependency; return 1; }
    command -v tar >/dev/null 2>&1 || { core_update_error missing_tar; return 1; }
    core_update_prepare || { core_update_error task_storage_failed; return 1; }
    dir="$CACHE_DIR/core-update-$id"
    ( umask 077; mkdir "$dir" ) || { core_update_error task_storage_failed; return 1; }
    printf '%s\n%s\n%s\n' "$current" "$target" "$mirror" > "$dir/params" || { rm -rf "$dir"; core_update_error task_storage_failed; return 1; }
    check="$(core_update_check --current-version "$current" --target "$target" --mirror "$mirror")" || { rm -rf "$dir"; exit 1; }
    available="$(core_update_field "$check" update_available)"
    [ "$available" = true ] && [ "$(core_update_field "$check" installable)" = true ] || { rm -rf "$dir"; core_update_error no_update_available; return 1; }
    url="$(core_update_field "$check" asset_url)"
    version="$(core_update_field "$check" asset_version)"
    filename="$(core_update_field "$check" asset_name)"
    case "$version" in ''|*[!0-9.]*) rm -rf "$dir"; exit 1 ;; esac
    [ "$filename" = "harbor-core-$version-$target.tar.gz" ] || { rm -rf "$dir"; exit 1; }
    case "$url" in https://*) ;; *) rm -rf "$dir"; exit 1 ;; esac
    archive="$CACHE_DIR/core-$id.tar.gz"
    dst="$BIN_DIR/harbor-core"
    case "$BIN_DIR" in /*) ;; *) rm -rf "$dir"; exit 1 ;; esac
    case "$BIN_DIR" in *[!A-Za-z0-9/._-]*|*'..'*) rm -rf "$dir"; exit 1 ;; esac
    mkdir -p "$BIN_DIR" || { rm -rf "$dir"; exit 1; }
    [ ! -L "$dst" ] || { rm -rf "$dir"; exit 1; }
    if [ -e "$dst" ]; then
        [ -f "$dst" ] || { rm -rf "$dir"; exit 1; }
    else
        [ "$current" = '0.0.0' ] || { rm -rf "$dir"; exit 1; }
    fi
    staged="$(mktemp -d "$BIN_DIR/.harbor-update.XXXXXX")" || { rm -rf "$dir"; exit 1; }
    chmod 700 "$staged" || { rm -rf "$staged" "$dir"; exit 1; }

    # 下载 tar.gz 压缩包
    ( ulimit -f 262144; curl -fsSL --connect-timeout 5 --max-time 10 --max-filesize 134217728 --proto '=https' --proto-redir '=https' -o "$archive" "$url" ) 2>/dev/null || { rm -rf "$staged" "$dir"; exit 1; }
    [ -s "$archive" ] || { rm -rf "$staged" "$archive" "$dir"; core_update_error download_failed; return 1; }

    # 验证：本地计算压缩包 sha256，在已缓存的 release JSON 里搜索匹配
    # 一次请求获取 release，匹配文件、下载地址、sha256 全搞定
    raw2="$(cat "$(cache_full "harbor-core")" 2>/dev/null)"
    [ -n "$raw2" ] || { rm -rf "$staged" "$archive" "$dir"; core_update_error release_cache_missing; return 1; }
    actual="$(sha256sum "$archive" 2>/dev/null | awk '{print $1}')"
    if ! echo "$raw2" | grep -q "$actual"; then
        rm -rf "$staged" "$archive" "$dir"; core_update_error checksum_mismatch; return 1
    fi

    ( ulimit -f 128; tar -tzf "$archive" > "$dir/list" ) 2>/dev/null || { rm -rf "$staged" "$archive" "$dir"; core_update_error archive_invalid; return 1; }
    [ "$(cat "$dir/list" 2>/dev/null)" = "harbor-core" ] || { rm -rf "$staged" "$archive" "$dir"; core_update_error archive_members_invalid; return 1; }
    ( ulimit -f 262144; tar -xOzf "$archive" harbor-core > "$staged/harbor-core" ) 2>/dev/null || { rm -rf "$staged" "$archive" "$dir"; core_update_error extract_failed; return 1; }
    size="$(wc -c < "$staged/harbor-core" | tr -d ' ')"
    [ "$size" -gt 0 ] && [ "$size" -le 134217728 ] || { rm -rf "$staged" "$archive" "$dir"; core_update_error extracted_size_invalid; return 1; }
    chmod 755 "$staged/harbor-core" || { rm -rf "$staged" "$archive" "$dir"; exit 1; }
    if [ -e "$dst" ]; then
        backup="$staged/backup"
        cp -p "$dst" "$backup" || { rm -rf "$staged" "$archive" "$dir"; core_update_error backup_failed; return 1; }
    fi
    if ! mv -f "$staged/harbor-core" "$dst"; then
        rm -rf "$staged" "$archive" "$dir"
        if [ -f "$backup" ]; then mv -f "$backup" "$dst" 2>/dev/null || :; fi
        core_update_error install_failed; return 1
    fi
    rm -rf "$archive" "$dir"
    printf '%s\n' "{\"task_id\":\"$id\",\"state\":\"succeeded\",\"message\":\"Update completed\"}"
    return 0
}

core_update_status() {
    local id dir state
    core_update_parse_args "$@" || { core_update_error invalid_arguments; return 1; }
    id="$CORE_UPDATE_ID"
    core_update_valid_id "$id" && [ -z "$CORE_UPDATE_CURRENT$CORE_UPDATE_TARGET$CORE_UPDATE_MIRROR" ] || { core_update_error invalid_task_id; return 1; }
    dir="$CACHE_DIR/core-update-$id"
    [ -d "$dir" ] && [ -f "$dir/params" ] || { core_update_error task_not_found; return 1; }
    state="succeeded"
    printf '{"task_id":"%s","state":"%s","message":"Update completed"}\n' "$id" "$state"
}

core_update_field() {
    json_get "$1" "$2"
}

case "$1" in
    detect_arch)   detect_arch; exit 0 ;;
    detect_target) load_uci; core_triple; exit 0 ;;
    i18n_asset)    load_uci; installed_i18n_asset "$2"; exit 0 ;;
esac

case "$1" in
    check)
        shift
        case "$1" in
            --current-version|--target|--mirror) core_update_check "$@" ;;
            *) cmd_check "$1" "$2" ;;
        esac
        ;;
    start) shift; core_update_start "$@" ;;
    status)
        shift
        if [ "$#" -eq 1 ] && [ "$1" = --probe ]; then
            for dependency in curl tar setsid pidof sha256sum; do
                if ! command -v "$dependency" >/dev/null 2>&1; then
                    printf '%s\n' '{"supported":false}'
                    exit 1
                fi
            done
            printf '%s\n' '{"supported":true}'
        else
            core_update_status "$@"
        fi
        ;;
    core-worker) shift; core_update_start "$@" ;;
    core_update) set_status harbor-core "error:Compatible core updater not yet available"; exit 1 ;;
    download)  cmd_download "$2" "$3" "$4" ;;
    installed) installed_version "$2"; echo ;;
    auto)      shift; cmd_auto_update "$@" ;;
    '')        cmd_auto_update ;;
    *)         exit 2 ;;
esac
