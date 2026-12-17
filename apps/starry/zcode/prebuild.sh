#!/usr/bin/env bash
set -euo pipefail

host_os="$(uname -s)"
host_arch="$(uname -m)"
if [[ "$host_os" != "Linux" ]]; then
    echo "error: apps/starry/zcode prebuild requires a Linux host to run staged Alpine apk (got ${host_os}/${host_arch})" >&2
    exit 1
fi

app_dir="${STARRY_APP_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
workspace="${STARRY_WORKSPACE:-$(cd "$app_dir/../../.." && pwd)}"
arch="${STARRY_ARCH:-x86_64}"
rootfs_img="${STARRY_ROOTFS:-}"
overlay_dir="${STARRY_OVERLAY_DIR:-}"
staging_root="${STARRY_STAGING_ROOT:-}"

ZCODE_REPO="https://github.com/zai-org/ZCode.git"
ZCODE_COMMIT="82a618d43999f50b22115cfba5d602ec2c6b9e8b"
ZCODE_CLI_VERSION="0.18.4"

asset_dir="$workspace/target/zcode/assets/${ZCODE_COMMIT}"
src_dir="$workspace/target/zcode/src"
apk_cache_root="$workspace/target/zcode/apk-cache"
tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/starry-zcode.XXXXXX")"
own_staging=0
declare -A base_lib_sha256=()

cleanup() {
    rm -rf "$tmp_dir"
    if [[ "$own_staging" -eq 1 && -n "$staging_root" ]]; then
        chmod -R u+rwX "$staging_root" 2>/dev/null || true
        rm -rf "$staging_root"
    fi
}
trap cleanup EXIT INT TERM

if [[ "$arch" != "x86_64" ]]; then
    echo "error: apps/starry/zcode currently supports x86_64 only (got $arch)" >&2
    exit 1
fi
[[ -n "$overlay_dir" ]] || { echo "error: STARRY_OVERLAY_DIR is required" >&2; exit 1; }
[[ -n "$rootfs_img" ]]  || { echo "error: STARRY_ROOTFS is required" >&2; exit 1; }

if [[ -z "$staging_root" ]]; then
    staging_root="$(mktemp -d "${TMPDIR:-/tmp}/starry-zcode-staging.XXXXXX")"
    own_staging=1
fi

qemu_runner=""

find_qemu_runner() {
    local candidate
    for candidate in qemu-x86_64-static qemu-x86_64; do
        if command -v "$candidate" >/dev/null 2>&1; then
            command -v "$candidate"
            return 0
        fi
    done
    return 1
}

ensure_host_tools() {
    local missing=()
    local cmd
    for cmd in install readelf debugfs truncate e2fsck resize2fs dumpe2fs; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done

    if [[ "$host_os" != "Linux" || "$host_arch" != "x86_64" ]]; then
        if qemu_runner="$(find_qemu_runner)"; then
            :
        else
            missing+=(qemu-x86_64-static)
        fi
    fi

    if [[ ${#missing[@]} -eq 0 ]]; then
        return
    fi

    if [[ "${TGOSKITS_PREBUILT_CONTAINER:-}" = 1 ]]; then
        echo "error: missing host dependencies in prepared container: ${missing[*]}" >&2
        exit 1
    fi
    echo "error: missing required host tools: ${missing[*]}" >&2
    exit 1
}

prepare_zcode_bundle() {
    local cached_cjs="$asset_dir/zcode.cjs"
    local cached_builtin="$asset_dir/provider/zcode-builtin.json"
    mkdir -p "$asset_dir/provider"

    if [[ -n "${ZCODE_DIST_DIR:-}" ]]; then
        [[ -f "$ZCODE_DIST_DIR/zcode.cjs" ]] || {
            echo "error: ZCODE_DIST_DIR missing zcode.cjs: $ZCODE_DIST_DIR" >&2
            exit 1
        }
        [[ -f "$ZCODE_DIST_DIR/provider/zcode-builtin.json" ]] || {
            echo "error: ZCODE_DIST_DIR missing provider/zcode-builtin.json: $ZCODE_DIST_DIR" >&2
            exit 1
        }
        echo "prebuild: staging zcode $ZCODE_CLI_VERSION from ZCODE_DIST_DIR=$ZCODE_DIST_DIR"
        install -Dm0644 "$ZCODE_DIST_DIR/zcode.cjs" "$cached_cjs"
        install -Dm0644 "$ZCODE_DIST_DIR/provider/zcode-builtin.json" "$cached_builtin"
    elif [[ -f "$cached_cjs" && -f "$cached_builtin" ]]; then
        echo "prebuild: reusing cached zcode $ZCODE_CLI_VERSION ($ZCODE_COMMIT)"
    else
        local cmd
        for cmd in git node pnpm; do
            command -v "$cmd" >/dev/null 2>&1 || {
                echo "error: building ZCode from source requires $cmd (or pass ZCODE_DIST_DIR)" >&2
                exit 1
            }
        done
        echo "prebuild: building ZCode @zcode/cli from source ($ZCODE_COMMIT)..."
        if [[ ! -d "$src_dir/.git" ]]; then
            rm -rf "$src_dir"
            git clone "$ZCODE_REPO" "$src_dir"
        fi
        git -C "$src_dir" fetch origin "$ZCODE_COMMIT" --depth=1 || true
        git -C "$src_dir" checkout --force "$ZCODE_COMMIT"
        pnpm --dir "$src_dir" --filter @zcode/cli... install --frozen-lockfile
        pnpm --dir "$src_dir" --filter @zcode/cli... build
        install -Dm0644 "$src_dir/apps/zcode-cli/packages/cli/dist/zcode.cjs" "$cached_cjs"
        install -Dm0644 "$src_dir/apps/zcode-cli/packages/cli/dist/provider/zcode-builtin.json" "$cached_builtin"
    fi

    install -Dm0644 "$cached_cjs" "$overlay_dir/opt/zcode/zcode.cjs"
    install -Dm0644 "$cached_builtin" "$overlay_dir/opt/zcode/provider/zcode-builtin.json"

    mkdir -p "$overlay_dir/usr/local/bin"
    cat << 'WRAPPER' > "$overlay_dir/usr/local/bin/zcode"
#!/bin/sh
exec /usr/bin/node /opt/zcode/zcode.cjs "$@"
WRAPPER
    chmod 0755 "$overlay_dir/usr/local/bin/zcode"
}

run_in_staging() {
    if [[ "$host_os" = "Linux" && "$host_arch" = "x86_64" ]]; then
        env -u LD_PRELOAD \
            SSL_CERT_FILE="$staging_root/etc/ssl/certs/ca-certificates.crt" \
            "$staging_root/lib/ld-musl-x86_64.so.1" \
            --library-path "$staging_root/lib:$staging_root/usr/lib:$staging_root/usr/local/lib" \
            "$@"
    else
        env -u LD_PRELOAD \
            QEMU_LD_PREFIX="$staging_root" \
            LD_LIBRARY_PATH="$staging_root/lib:$staging_root/usr/lib:$staging_root/usr/local/lib" \
            "$qemu_runner" -U LD_PRELOAD -L "$staging_root" "$@"
    fi
}

normalize_guest_path() {
    local path="$1"
    local part
    local -a raw=()
    local -a parts=()
    local IFS="/"
    read -ra raw <<< "$path"
    for part in "${raw[@]}"; do
        case "$part" in
            ""|".") continue ;;
            "..")
                if [[ ${#parts[@]} -gt 0 ]]; then
                    unset 'parts[${#parts[@]}-1]'
                fi
                ;;
            *) parts+=("$part") ;;
        esac
    done
    local joined=""
    for part in "${parts[@]}"; do
        joined+="/$part"
    done
    printf '%s\n' "${joined:-/}"
}

resolve_in_staging() {
    local gp
    gp="$(normalize_guest_path "$1")"
    local hops=0
    local target dir
    while [[ -L "$staging_root$gp" ]]; do
        hops=$((hops + 1))
        if [[ "$hops" -gt 40 ]]; then
            echo "error: too many symlink levels resolving $1 in staging" >&2
            exit 1
        fi
        target="$(readlink "$staging_root$gp")"
        if [[ "$target" == /* ]]; then
            gp="$(normalize_guest_path "$target")"
        else
            dir="${gp%/*}"
            [[ -n "$dir" ]] || dir="/"
            gp="$(normalize_guest_path "$dir/$target")"
        fi
    done
    printf '%s\n' "$gp"
}

snapshot_base_libs() {
    local d entry gp resolved
    local -a gps=()
    local -a targets=()
    for d in lib usr/lib usr/local/lib; do
        [[ -d "$staging_root/$d" ]] || continue
        for entry in "$staging_root/$d"/*.so*; do
            [[ -e "$entry" || -L "$entry" ]] || continue
            gp="/$d/${entry##*/}"
            resolved="$(resolve_in_staging "$gp")"
            [[ -f "$staging_root$resolved" ]] || continue
            gps+=("$gp")
            targets+=("$staging_root$resolved")
        done
    done
    if [[ ${#targets[@]} -eq 0 ]]; then
        return 0
    fi
    local -a hashes=()
    mapfile -t hashes < <(sha256sum "${targets[@]}" | awk '{print $1}')
    local i
    for ((i = 0; i < ${#gps[@]}; i++)); do
        base_lib_sha256["${gps[$i]}"]="${hashes[$i]}"
    done
}

lib_unchanged_from_base() {
    local gp="$1"
    local resolved_gp="$2"
    local prev="${base_lib_sha256[$gp]:-}"
    [[ -n "$prev" ]] || return 1
    local curr
    curr="$(sha256sum "$staging_root$resolved_gp" | awk '{print $1}')"
    [[ "$curr" = "$prev" ]]
}

copy_to_overlay() {
    local guest_path="$1"
    local mode="$2"
    local resolved_gp src dst
    resolved_gp="$(resolve_in_staging "$guest_path")"
    src="$staging_root$resolved_gp"
    dst="$overlay_dir$guest_path"
    [[ -f "$src" ]] || { echo "error: missing $guest_path in staging rootfs" >&2; exit 1; }
    install -Dm"$mode" "$src" "$dst"
}

copy_so_closure() {
    local pending=("$@")
    local seen=" "
    local gp resolved_gp lib d gp_lib resolved_lib
    while [[ ${#pending[@]} -gt 0 ]]; do
        gp="${pending[0]}"
        pending=("${pending[@]:1}")
        case "$seen" in
            *" $gp "*) continue ;;
        esac
        seen+="$gp "
        resolved_gp="$(resolve_in_staging "$gp")"
        while IFS= read -r lib; do
            case "$lib" in
                ""|ld-musl-*.so*|libc.musl-*.so*|libc.so*) continue ;;
            esac
            for d in lib usr/lib usr/local/lib; do
                gp_lib="/$d/$lib"
                if [[ -e "$staging_root$gp_lib" || -L "$staging_root$gp_lib" ]]; then
                    resolved_lib="$(resolve_in_staging "$gp_lib")"
                    [[ -f "$staging_root$resolved_lib" ]] || continue
                    if ! lib_unchanged_from_base "$gp_lib" "$resolved_lib"; then
                        copy_to_overlay "$gp_lib" 0644
                    fi
                    pending+=("$gp_lib")
                    break
                fi
            done
        done < <(readelf -d "$staging_root$resolved_gp" 2>/dev/null | sed -n 's/.*Shared library: \[\(.*\)\].*/\1/p')
    done
}

id_map_is_full_identity() {
    local map_file="$1"
    [[ -r "$map_file" ]] || return 1
    local line count=0 a b c extra
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -n "${line//[[:space:]]/}" ]] || continue
        count=$((count + 1))
        [[ "$count" -eq 1 ]] || return 1
        read -r a b c extra <<< "$line" || return 1
        [[ -z "${extra:-}" && "$a" = "0" && "$b" = "0" && "$c" = "4294967295" ]] || return 1
    done < "$map_file"
    [[ "$count" -eq 1 ]]
}

linux_has_effective_cap_chown() {
    [[ -r /proc/self/status ]] || return 1
    local key val cap_hex=""
    while IFS=: read -r key val; do
        if [[ "$key" = "CapEff" ]]; then
            cap_hex="${val//[[:space:]]/}"
            break
        fi
    done < /proc/self/status
    [[ -n "$cap_hex" && "$cap_hex" =~ ^[0-9a-fA-F]+$ ]] || return 1
    local last_nibble="${cap_hex: -1}"
    (( (16#$last_nibble & 1) != 0 ))
}

host_requires_fakeroot() {
    if [[ "$host_os" != "Linux" ]]; then
        return 1
    fi
    if [[ -n "${FAKEROOTKEY:-}" ]]; then
        return 1
    fi
    if [[ "$EUID" -eq 0 ]] \
        && id_map_is_full_identity /proc/self/uid_map \
        && id_map_is_full_identity /proc/self/gid_map \
        && linux_has_effective_cap_chown; then
        return 1
    fi
    return 0
}

extract_rootfs_to_staging() {
    local -a extract_cmd
    if host_requires_fakeroot; then
        if ! command -v fakeroot >/dev/null 2>&1; then
            echo "error: rootfs extraction without full host ownership privileges (EUID/uid_map/gid_map/CAP_CHOWN) requires fakeroot" >&2
            exit 1
        fi
        extract_cmd=(fakeroot -- debugfs)
    else
        extract_cmd=(debugfs)
    fi
    "${extract_cmd[@]}" -R "rdump / $staging_root" "$rootfs_img" >/dev/null
}

validate_staging_extraction() {
    local ls_out line entry
    local -a entries=() missing=() fields=()
    ls_out="$(debugfs -R "ls -p /" "$rootfs_img")"
    while IFS= read -r line; do
        [[ -n "${line//[[:space:]]/}" ]] || continue
        [[ "$line" == /* ]] || {
            echo "error: malformed debugfs ls -p entry: $line" >&2
            exit 1
        }
        IFS='/' read -ra fields <<< "${line#/}"
        entry="${fields[4]:-}"
        case "$entry" in
            ""|"."|"..") continue ;;
            *) entries+=("$entry") ;;
        esac
    done <<< "$ls_out"

    [[ ${#entries[@]} -gt 0 ]] || {
        echo "error: rootfs extraction into $staging_root is invalid; debugfs listed no top-level entries" >&2
        exit 1
    }

    for entry in "${entries[@]}"; do
        if [[ ! -e "$staging_root/$entry" && ! -L "$staging_root/$entry" ]]; then
            missing+=("$entry")
        fi
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        echo "error: rootfs extraction into $staging_root is incomplete; missing: ${missing[*]}" >&2
        exit 1
    fi

    local req
    for req in sbin/apk etc/apk lib usr/lib usr/bin; do
        if [[ ! -e "$staging_root/$req" && ! -L "$staging_root/$req" ]]; then
            echo "error: extracted staging rootfs missing required path: $req" >&2
            exit 1
        fi
    done
    [[ -x "$staging_root/sbin/apk" ]] || { echo "error: base rootfs missing /sbin/apk" >&2; exit 1; }
}

verify_staged_node() {
    local node_ver
    node_ver="$(run_in_staging "$staging_root/usr/bin/node" -p 'process.versions.node')"
    case "$node_ver" in
        24.*) echo "prebuild: staged Node.js v${node_ver}" ;;
        *)
            echo "error: expected Node.js 24.x in Alpine v3.23 staging, got '${node_ver}'" >&2
            exit 1
            ;;
    esac
}

prepare_guest_runtime() {
    chmod -R u+rwX "$staging_root" 2>/dev/null || true
    rm -rf "$staging_root"
    mkdir -p "$staging_root"
    extract_rootfs_to_staging
    validate_staging_extraction
    snapshot_base_libs

    local alpine_branch="v3.23"
    local alpine_mirror="${ZCODE_ALPINE_MIRROR:-https://dl-cdn.alpinelinux.org/alpine}"
    local apk_cache_dir="$apk_cache_root/${arch}/${alpine_branch}"
    mkdir -p "$apk_cache_dir"
    [[ -f /etc/resolv.conf ]] && cp -f /etc/resolv.conf "$staging_root/etc/resolv.conf" || true
    printf '%s/%s/main\n%s/%s/community\n' \
        "$alpine_mirror" "$alpine_branch" "$alpine_mirror" "$alpine_branch" > "$staging_root/etc/apk/repositories"

    local -a apk_args=(
        add
        --root "$staging_root"
        --repositories-file "$staging_root/etc/apk/repositories"
        --keys-dir "$staging_root/etc/apk/keys"
        --cache-dir "$apk_cache_dir"
        --no-scripts
    )
    local -a pkgs=(nodejs icu-data-full ca-certificates bash ripgrep curl)

    echo "prebuild: installing Alpine ${alpine_branch} nodejs icu-data-full ca-certificates bash ripgrep curl..."
    if compgen -G "$apk_cache_dir/*.apk" >/dev/null; then
        if run_in_staging "$staging_root/sbin/apk" "${apk_args[@]}" --no-network "${pkgs[@]}"; then
            echo "prebuild: installed guest runtime & tools from offline apk cache"
        else
            echo "prebuild: offline apk cache miss; fetching from Alpine repositories..." >&2
            run_in_staging "$staging_root/sbin/apk" "${apk_args[@]}" "${pkgs[@]}"
        fi
    else
        run_in_staging "$staging_root/sbin/apk" "${apk_args[@]}" "${pkgs[@]}"
    fi

    verify_staged_node

    copy_to_overlay /usr/bin/node 0755
    copy_to_overlay /bin/bash 0755
    copy_to_overlay /usr/bin/rg 0755
    copy_to_overlay /usr/bin/curl 0755
    copy_so_closure /usr/bin/node /bin/bash /usr/bin/rg /usr/bin/curl

    if [[ -d "$staging_root/usr/share/icu" ]]; then
        mkdir -p "$overlay_dir/usr/share/icu"
        cp -a "$staging_root/usr/share/icu/." "$overlay_dir/usr/share/icu/"
    fi
    if [[ -f "$staging_root/etc/ssl/certs/ca-certificates.crt" ]]; then
        copy_to_overlay /etc/ssl/certs/ca-certificates.crt 0644
    fi
}

write_smoke_script() {
    mkdir -p "$overlay_dir/usr/bin"
    cat << 'SMOKE' > "$overlay_dir/usr/bin/zcode-offline-smoke.sh"
#!/bin/sh
set -eu

OK=0
WORK="/tmp/zcode-l1-home"

cleanup() {
    rm -rf "$WORK"
    if [ "$OK" -ne 1 ]; then
        echo "STARRY_ZCODE_L1_FAILED"
    fi
}
trap cleanup EXIT INT TERM

mkdir -p "$WORK/probe"
export HOME="$WORK"
export PATH="/usr/local/bin:/usr/bin:/bin:/sbin"

node_ver="$(node -v)"
echo "L1 node -v: $node_ver"
printf "%s\n" "$node_ver" | grep -q "^v24\."

sqlite_probe="$(node -e 'const { DatabaseSync } = require("node:sqlite"); const db = new DatabaseSync(":memory:"); console.log(db.prepare("SELECT 42 AS v").get().v);')"
echo "L1 node:sqlite: $sqlite_probe"
test "$sqlite_probe" = "42"

zcode_ver="$(zcode --version)"
echo "L1 zcode --version: $zcode_ver"
test "$zcode_ver" = "0.18.4"

zcode_help="$(zcode --help)"
echo "L1 zcode --help header: $(printf '%s\n' "$zcode_help" | head -n 1)"
printf "%s\n" "$zcode_help" | grep -q -- "--prompt"
printf "%s\n" "$zcode_help" | grep -q -- "--json"

zcode_doctor="$(zcode doctor --json)"
echo "L1 zcode doctor: $zcode_doctor"
printf "%s\n" "$zcode_doctor" | grep -q "0.18.4"
printf "%s\n" "$zcode_doctor" | grep -q "zcode-cli"

bash_ver="$(bash --version | head -n 1)"
echo "L1 bash --version: $bash_ver"
printf "%s\n" "$bash_ver" | grep -q "GNU bash"
test "$(bash -lc 'echo bash_ok')" = "bash_ok"

rg_ver="$(rg --version | head -n 1)"
echo "L1 rg --version: $rg_ver"
printf "%s\n" "$rg_ver" | grep -q "ripgrep"
printf "hello\nSTARRY_RG_PROBE line2\n" > "$WORK/probe/sample.txt"
rg -n "STARRY_RG_PROBE" "$WORK/probe" | grep -q "sample.txt:2:STARRY_RG_PROBE"

curl_ver="$(curl --version | head -n 1)"
echo "L1 curl --version: $curl_ver"
printf "%s\n" "$curl_ver" | grep -q "^curl "

git_ver="$(git --version)"
echo "L1 git --version: $git_ver"
printf "%s\n" "$git_ver" | grep -q "git version"

OK=1
echo "STARRY_ZCODE_L1_PASSED"
SMOKE
    chmod 0755 "$overlay_dir/usr/bin/zcode-offline-smoke.sh"

    install -Dm0755 "$app_dir/tests/zcode-suite.mjs" "$overlay_dir/usr/bin/zcode-suite.mjs"
    cat << 'L2WRAPPER' > "$overlay_dir/usr/bin/zcode-l2-test.sh"
#!/bin/sh
set -eu
export PATH="/usr/local/bin:/usr/bin:/bin:/sbin"
exec /usr/bin/node /usr/bin/zcode-suite.mjs
L2WRAPPER
    chmod 0755 "$overlay_dir/usr/bin/zcode-l2-test.sh"
}

ensure_rootfs_capacity() {
    local overlay_bytes required_bytes block_size free_blocks free_bytes
    overlay_bytes="$(du -sb "$overlay_dir" | awk '{print $1}')"
    required_bytes=$((overlay_bytes + 256 * 1024 * 1024))

    block_size="$(dumpe2fs -h "$rootfs_img" 2>/dev/null | awk -F: '/^Block size:/ {gsub(/[^0-9]/, "", $2); print $2; exit}')"
    free_blocks="$(dumpe2fs -h "$rootfs_img" 2>/dev/null | awk -F: '/^Free blocks:/ {gsub(/[^0-9]/, "", $2); print $2; exit}')"
    [[ -n "$block_size" && -n "$free_blocks" ]] || {
        echo "error: failed to read ext4 capacity from $rootfs_img" >&2
        exit 1
    }
    free_bytes=$((block_size * free_blocks))

    if [[ "$free_bytes" -ge "$required_bytes" ]]; then
        echo "prebuild: rootfs free space ($((free_bytes / 1048576)) MiB) is sufficient for overlay ($((overlay_bytes / 1048576)) MiB); skipping resize"
        return 0
    fi

    local grow_mib e2fsck_rc=0
    grow_mib=$(((required_bytes - free_bytes + 64 * 1024 * 1024) / (1024 * 1024)))
    echo "prebuild: growing per-run rootfs by +${grow_mib}M (free=$((free_bytes / 1048576)) MiB, overlay=$((overlay_bytes / 1048576)) MiB)..."
    truncate -s "+${grow_mib}M" "$rootfs_img"
    e2fsck -f -y "$rootfs_img" || e2fsck_rc=$?
    if [[ "$e2fsck_rc" -gt 1 ]]; then
        echo "error: e2fsck failed on $rootfs_img with code $e2fsck_rc" >&2
        exit "$e2fsck_rc"
    fi
    resize2fs "$rootfs_img"
}

ensure_host_tools
prepare_zcode_bundle
prepare_guest_runtime
write_smoke_script
ensure_rootfs_capacity
echo "prebuild: zcode L1/L2 overlay ready in $overlay_dir"
