#!/bin/bash
# moirai-git - one tool for the three Moirai ARSM repos
#
#   moirai          -> github moirai-os      (Buildroot layer, scripts, docs)
#   kernel-6.1      -> github moirai-kernel  (DTS, kernel defconfig)
#   device/rockchip -> github moirai-device  (product defconfig, partitions)
#
# Run from anywhere; the SDK root is found from this script's location
# (override with MOIRAI_SDK=/path). Works on the host and inside the build container.
set -euo pipefail

SELF="$(readlink -f "${BASH_SOURCE[0]}")"
SDK="${MOIRAI_SDK:-$(cd "$(dirname "$SELF")/../.." && pwd)}"
REPOS=(moirai kernel-6.1 device/rockchip)
MAX_HEADER=72
MAX_FILE_KB=1024

# ---------- output helpers ----------
if [ -t 1 ]; then
    B=$'\e[1m'; D=$'\e[2m'; R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; C=$'\e[36m'; N=$'\e[0m'
else
    B= D= R= G= Y= C= N=
fi
info() { echo "${C}i${N}  $*"; }
ok()   { echo "${G}✔${N}  $*"; }
warn() { echo "${Y}!${N}  $*"; }
err()  { echo "${R}✖${N}  $*" >&2; }
die()  { err "$*"; exit 1; }
exec 3<&0   # prompts read from the original stdin, even inside 'while read' loops
ask()  { local a; read -r -p "$1" a <&3 || true; echo "$a"; }
yes()  { local a; a="$(ask "$1 [y/N]: ")"; [[ "$a" =~ ^[Yy] ]]; }

# git in a repo; safe.directory=* because files are owned by another uid
g() { local r="$1"; shift; git -c safe.directory='*' -C "$SDK/$r" "$@"; }

dirty_count() { g "$1" status --porcelain | wc -l; }
ahead_behind() {   # prints "ahead behind" vs upstream, or "- -" if none
    if g "$1" rev-parse --abbrev-ref '@{u}' >/dev/null 2>&1; then
        g "$1" rev-list --left-right --count 'HEAD...@{u}' | awk '{print $1, $2}'
    else
        echo "- -"
    fi
}
unpushed_tags() {  # local v* tags missing on origin (one network call per repo)
    local r="$1" remote
    remote="$(g "$r" ls-remote --tags origin 2>/dev/null | sed -n 's#.*refs/tags/\([^^]*\)$#\1#p')"
    g "$r" tag -l 'v*' | grep -vxF -f <(echo "$remote") || true
}

# ---------- status ----------
cmd_status() {
    [ "${1:-}" = "--fetch" ] && for r in "${REPOS[@]}"; do g "$r" fetch -q --tags || warn "$r: fetch failed"; done
    local r br ahead behind n tag last ch chc sy syc any_dirty=0
    printf "${B}%-16s %-8s %-10s %-9s %-8s %s${N}\n" REPO BRANCH CHANGES SYNC TAG "LAST COMMIT"
    for r in "${REPOS[@]}"; do
        br="$(g "$r" rev-parse --abbrev-ref HEAD)"
        n="$(dirty_count "$r")"
        read -r ahead behind <<<"$(ahead_behind "$r")"
        tag="$(g "$r" describe --tags --abbrev=0 --match 'v*' 2>/dev/null || echo -)"
        last="$(g "$r" log -1 --format='%h %s (%cr)' | cut -c1-58)"
        if [ "$n" -gt 0 ]; then ch="$n files"; chc="$Y"; any_dirty=1; else ch="clean"; chc="$G"; fi
        if [ "$ahead" = "-" ]; then sy="no upstr"; syc="$D"
        elif [ "$ahead" -gt 0 ] || [ "$behind" -gt 0 ]; then sy="+$ahead/-$behind"; syc="$Y"
        else sy="synced"; syc="$G"; fi
        # pad plain text first, then colour, so columns line up
        printf "%-16s %-8s %s%-10s%s %s%-9s%s %-8s %s\n" "$r" "$br" "$chc" "$ch" "$N" "$syc" "$sy" "$N" "$tag" "$last"
    done
    echo
    for r in "${REPOS[@]}"; do
        [ "$(dirty_count "$r")" -gt 0 ] || continue
        echo "${B}== $r${N}"
        g "$r" status -s | sed 's/^/   /'
    done
    if [ "$any_dirty" = 0 ]; then ok "All repos clean."; fi
    echo "${D}SYNC = +commits to push / -commits to pull (as of last fetch; use --fetch to refresh)${N}"
}

# ---------- checks (run before commit; also 'moirai-git check') ----------
dts_name() {
    local n
    n="$(grep -h '^RK_KERNEL_DTS_NAME=' "$SDK/output/.config" 2>/dev/null | cut -d'"' -f2 || true)"
    echo "${n:-moirai-arsm-nand}"
}

check_dts() {
    local dts dtb cc
    dts="$(dts_name)"
    cc="$(ls -d "$SDK"/prebuilts/gcc/linux-x86/arm/gcc-arm-*-linux-gnueabihf/bin 2>/dev/null | head -n1)"
    if [ -z "$cc" ] || [ ! -f "$SDK/kernel-6.1/.config" ]; then
        warn "DTS check skipped (no toolchain or kernel .config yet)"; return 0
    fi
    info "Compiling ${dts}.dtb ..."
    local out
    if out="$(make -s -C "$SDK/kernel-6.1" ARCH=arm \
              CROSS_COMPILE="$cc/$(basename "$(ls "$cc"/*-gcc | head -n1)" gcc)" \
              "${dts}.dtb" 2>&1)"; then
        ok "DTS compiles: ${dts}.dtb"
    else
        echo "$out" | grep -vi "warning" | tail -n 8 | sed 's/^/   /'
        err "DTS does not compile - fix it before committing (this is what broke v1.0.6)."
        return 1
    fi
}

check_scripts() {   # shell syntax + exec bit for overlay scripts and our tools
    local f fail=0
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        head -c 64 "$f" | grep -q '^#!.*sh' || continue
        if ! bash -n "$f" 2>/tmp/.mg_err.$$; then
            err "syntax error in ${f#$SDK/}:"; sed 's/^/   /' /tmp/.mg_err.$$; fail=1
        fi
        case "$f" in
            */init.d/S*|*/usr/bin/*|*/usr/sbin/*|*/scripts/*)
                [ -x "$f" ] || { err "not executable: ${f#$SDK/} (chmod +x)"; fail=1; } ;;
        esac
    done < <(find "$SDK/moirai/buildroot-external/board" "$SDK/moirai/scripts" -type f 2>/dev/null)
    rm -f /tmp/.mg_err.$$
    if [ "$fail" = 0 ]; then ok "Overlay/scripts: syntax and exec bits OK"; fi
    return $fail
}

check_br_defconfig() {
    local f="$SDK/moirai/buildroot-external/configs/moirai_arsm_nand_br_defconfig" inc
    [ -f "$f" ] || return 0
    inc="$(sed -n 's/^#include "\(.*\)"/\1/p' "$f" | head -n1)"
    if [ -n "$inc" ] && [ ! -f "$SDK/buildroot/configs/$inc" ]; then
        err "Buildroot defconfig includes missing $inc"; return 1
    fi
    if grep -qE '^BR2_PACKAGE_CURL=' "$f"; then
        err "BR2_PACKAGE_CURL is a legacy symbol - use BR2_PACKAGE_LIBCURL_CURL"; return 1
    fi
    ok "Buildroot defconfig OK"
}

# Checks on what is staged in a repo: binaries, big files, secrets, forbidden paths
check_staged() {
    local r="$1" fail=0 f add del size
    while IFS=$'\t' read -r add del f; do
        [ -n "$f" ] || continue
        if [ "$add" = "-" ]; then
            err "$r: binary file staged: $f (build outputs/binaries never go in git)"; fail=1
        fi
        if g "$r" cat-file -e ":$f" 2>/dev/null; then
            size=$(( $(g "$r" cat-file -s ":$f") / 1024 ))
            [ "$size" -gt "$MAX_FILE_KB" ] && { err "$r: $f is ${size} KB (> ${MAX_FILE_KB} KB)"; fail=1; }
        fi
        case "$f" in
            *.img|*.ubi|*.dtb|*.ko|*.o|*/version-overlay/*|*local.mk|*.pem|*id_rsa*|*id_ed25519*)
                err "$r: $f must not be committed"; fail=1 ;;
        esac
    done < <(g "$r" diff --cached --numstat)
    if g "$r" diff --cached -U0 | grep -qE '^\+.*(BEGIN [A-Z ]*PRIVATE KEY|password[[:space:]]*=|AKIA[0-9A-Z]{16})'; then
        err "$r: staged change looks like it contains a secret (key/password)"; fail=1
    fi
    if g "$r" diff --cached -U0 | grep -q '^[-+]CONFIG_LOCALVERSION='; then
        warn "$r: CONFIG_LOCALVERSION changed - normally only in a 'chore(release): vX.Y.Z' commit"
    fi
    return $fail
}

cmd_check() {
    local fail=0
    check_dts || fail=1
    check_scripts || fail=1
    check_br_defconfig || fail=1
    [ "$fail" = 0 ] && ok "All checks passed." || die "Checks failed."
}

# ---------- commit ----------
TYPES=(feat fix docs style refactor perf test build ci chore revert)
TYPE_DESC=("new feature" "bug fix" "documentation only" "formatting, no logic change"
           "restructure, no feature/fix" "performance" "tests"
           "build system / packages / defconfig" "CI config" "maintenance, release stamps" "revert a commit")

suggest_scope() {   # from staged paths -> most common area
    local r="$1"
    g "$r" diff --cached --name-only | while read -r p; do
        case "$r:$p" in
            moirai:buildroot-external/configs/*)            echo buildroot ;;
            moirai:buildroot-external/package/*)            echo "$(echo "$p" | cut -d/ -f3)" ;;
            moirai:buildroot-external/board/*/rootfs-overlay/etc/init.d/*) echo init ;;
            moirai:buildroot-external/board/*)              echo rootfs ;;
            moirai:scripts/*)                               echo scripts ;;
            moirai:docker/*)                                echo docker ;;
            moirai:docs/*|moirai:*.md)                      echo docs ;;
            kernel-6.1:arch/arm/boot/dts/*)                 echo dts ;;
            kernel-6.1:arch/arm/configs/*)                  echo defconfig ;;
            kernel-6.1:drivers/*)                           echo "$(echo "$p" | cut -d/ -f2)" ;;
            device/rockchip:*parameter*)                    echo partitions ;;
            device/rockchip:.chips/*)                       echo board ;;
            device/rockchip:common/*)                       echo build ;;
            *)                                              echo "" ;;
        esac
    done | grep -v '^$' | sort | uniq -c | sort -rn | awk 'NR==1{print $2}'
}

suggest_type() {
    local r="$1" files
    files="$(g "$r" diff --cached --name-only)"
    # only the release stamp changed -> chore(release)
    if [ -n "$files" ] && ! g "$r" diff --cached -U0 | grep -E '^[-+][^-+]' | grep -vq 'CONFIG_LOCALVERSION'; then
        echo chore; return
    fi
    if echo "$files" | grep -qvE '(\.md$|^docs/)'; then
        echo "$files" | grep -qE '(defconfig|\.mk$|Config\.in$|docker/)' && ! echo "$files" | grep -qE '\.(dts|c|h|sh)$|init\.d/' \
            && { echo build; return; }
        echo feat
    else
        echo docs
    fi
}

stage_files() {   # interactive staging for one repo; returns 1 if user skips
    local r="$1" a f
    echo
    echo "${B}== $r${N}"
    g "$r" status -s | sed 's/^/   /'
    if [ -n "$(g "$r" diff --cached --name-only)" ]; then
        info "Some files are already staged."
    fi
    a="$(ask "   Stage [a]ll, [p]ick files, [k]eep current staging, [s]kip repo? [a]: ")"
    case "${a:-a}" in
        a|A) g "$r" add -A ;;
        p|P)
            while IFS= read -r f; do
                if yes "     add ${f}?"; then g "$r" add -A -- "$f"; fi
            done < <(g "$r" status --porcelain | cut -c4- | sed 's/.* -> //')
            ;;
        k|K) ;;
        *) return 1 ;;
    esac
    [ -n "$(g "$r" diff --cached --name-only)" ] || { warn "nothing staged in $r"; return 1; }
    echo "   ${D}staged:${N}"
    g "$r" diff --cached --stat | sed 's/^/     /'
}

build_message() {   # sets MSG
    local r="$1" st ss t i scope subject body line header first
    st="$(suggest_type "$r")"; ss="$(suggest_scope "$r")"
    echo
    for i in "${!TYPES[@]}"; do
        printf "   %2d  %-9s %s%s\n" $((i+1)) "${TYPES[$i]}" "${TYPE_DESC[$i]}" \
            "$([ "${TYPES[$i]}" = "$st" ] && echo "  ${G}<- suggested${N}")"
    done
    i="$(ask "   Type [1-11, Enter = $st]: ")"
    if [ -z "$i" ]; then t="$st"
    elif [[ "$i" =~ ^[0-9]+$ ]] && [ "$i" -ge 1 ] && [ "$i" -le 11 ]; then t="${TYPES[$((i-1))]}"
    else die "invalid type"; fi

    scope="$(ask "   Scope [Enter = ${ss:-none}, '-' = none]: ")"
    [ -z "$scope" ] && scope="$ss"
    [ "$scope" = "-" ] && scope=""

    while :; do
        subject="$(ask "   Subject (imperative, e.g. 'add RS485 MODBUS poller'): ")"
        subject="${subject%.}"                          # no trailing period; case kept as typed
        subject="$(echo "$subject" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
        [ -n "$subject" ] || { warn "subject is required"; continue; }
        header="${t}${scope:+($scope)}: ${subject}"
        if [ "${#header}" -gt "$MAX_HEADER" ]; then
            warn "header is ${#header} chars (max $MAX_HEADER) - shorten it"; continue
        fi
        first="${subject%% *}"
        if [[ "$first" =~ ^[A-Za-z]+(ed|ing)$ ]]; then
            warn "'$first' is not imperative (write 'add', not 'added'/'adding')"
            yes "   keep it anyway?" || continue
        fi
        break
    done

    echo "   Body: WHY + how it was tested (e.g. 'Tested on arsm-dev1'). Blank line ends."
    body=""
    while IFS= read -r -p "   > " line <&3; do
        [ -z "$line" ] && break
        body+="$line"$'\n'
    done
    MSG="$header"
    [ -n "$body" ] && MSG+=$'\n\n'"${body%$'\n'}"
    return 0
}

commit_repo() {
    local r="$1" a tmp
    stage_files "$r" || { info "skipped $r"; return 0; }
    if ! check_staged "$r"; then
        yes "   ${R}Problems found.${N} Commit anyway?" || { info "not committed; fix and rerun"; return 0; }
    fi
    if [ "$r" = kernel-6.1 ] && g "$r" diff --cached --name-only | grep -q '\.dts'; then
        check_dts || { yes "   Commit a DTS that does not compile?" || return 0; }
    fi
    if [ "$r" = moirai ]; then check_scripts || { yes "   Commit anyway?" || return 0; }; fi

    build_message "$r"
    while :; do
        echo
        echo "   ${D}─────── $r ───────${N}"
        echo "$MSG" | sed 's/^/   /'
        echo "   ${D}────────────────────${N}"
        a="$(ask "   Commit? [Y/n/e(dit)/r(edo)]: ")"
        case "${a:-y}" in
            y|Y) g "$r" commit -q -F - <<<"$MSG"; ok "$r: $(g "$r" log -1 --format='%h %s')"; return 0 ;;
            e|E) tmp="$(mktemp)"; echo "$MSG" >"$tmp"; "${EDITOR:-vi}" "$tmp" <&3
                 MSG="$(grep -v '^#' "$tmp")"; rm -f "$tmp" ;;
            r|R) build_message "$r" ;;
            *)   info "not committed (changes stay staged)"; return 0 ;;
        esac
    done
}

cmd_commit() {
    local r any=0 targets=("${REPOS[@]}")
    [ $# -gt 0 ] && targets=("$@")
    for r in "${targets[@]}"; do
        [[ " ${REPOS[*]} " == *" $r "* ]] || die "unknown repo '$r' (use: ${REPOS[*]})"
        [ "$(dirty_count "$r")" -gt 0 ] || continue
        any=1
        commit_repo "$r"
    done
    [ "$any" = 1 ] || { ok "Nothing to commit - all repos clean."; return 0; }
    echo
    cmd_status | head -n 4 || true
    echo
    info "Next: ./moirai-git push"
}

# ---------- push / pull ----------
cmd_push() {
    local r ahead behind todo=() tags
    for r in "${REPOS[@]}"; do
        read -r ahead behind <<<"$(ahead_behind "$r")"
        tags="$(unpushed_tags "$r" | xargs)"
        if [ "$ahead" = "-" ] || [ "$ahead" -gt 0 ] || [ -n "$tags" ]; then
            echo "   $r: ${ahead} commit(s)${tags:+, tags: $tags}"
            todo+=("$r")
        fi
    done
    [ ${#todo[@]} -gt 0 ] || { ok "Nothing to push."; return 0; }
    for r in "${REPOS[@]}"; do
        [ "$(dirty_count "$r")" -gt 0 ] && warn "$r still has uncommitted changes (they are not pushed)"
    done
    yes "Push these to GitHub?" || return 0
    for r in "${todo[@]}"; do
        if g "$r" push -q --follow-tags origin HEAD 2>&1 | sed 's/^/   /'; [ "${PIPESTATUS[0]}" -eq 0 ]; then
            ok "$r pushed"
        else
            err "$r push failed (no SSH key here? push from the host, not the container)"
        fi
    done
}

cmd_pull() {
    local r
    for r in "${REPOS[@]}"; do
        if g "$r" pull -q --ff-only 2>&1 | sed 's/^/   /'; [ "${PIPESTATUS[0]}" -eq 0 ]; then
            ok "$r up to date"
        else
            err "$r: cannot fast-forward (local commits or uncommitted changes) - resolve by hand"
        fi
    done
}

# ---------- tag / log / diff ----------
cmd_tag() {
    local v="${1:-}" msg="${2:-}" r
    [[ "$v" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "usage: moirai-git tag vX.Y.Z [\"message\"]"
    for r in "${REPOS[@]}"; do
        [ "$(dirty_count "$r")" -eq 0 ] || die "$r has uncommitted changes - commit first (incl. the kernel LOCALVERSION stamp)"
        g "$r" rev-parse -q --verify "refs/tags/$v" >/dev/null && die "$r already has tag $v"
    done
    if [ -f "$SDK/kernel-6.1/arch/arm/configs/myd_yr3506_nand_bsp_defconfig" ] && \
       ! grep -q "^CONFIG_LOCALVERSION=\"-moirai-$v\"" "$SDK/kernel-6.1/arch/arm/configs/myd_yr3506_nand_bsp_defconfig"; then
        warn "kernel LOCALVERSION is not -moirai-$v - was this version built with moirai-bsp.sh?"
        yes "Tag anyway?" || return 0
    fi
    [ -d "$SDK/moirai-versions/$v" ] || warn "no moirai-versions/$v snapshot found"
    for r in "${REPOS[@]}"; do
        g "$r" tag -a "$v" -m "Moirai ARSM $v${msg:+ - $msg}"
        ok "$r tagged $v at $(g "$r" rev-parse --short HEAD)"
    done
    info "Next: ./moirai-git push"
}

cmd_log() {
    local n="${1:-15}" r
    for r in "${REPOS[@]}"; do
        g "$r" log -n "$n" --date=format:'%Y-%m-%d %H:%M' --format="%ct%x09%ad%x09${r}%x09%h%x09%s%x09%an"
    done | sort -t$'\t' -k1,1nr -s | head -n "$n" | awk -F'\t' '{printf "%s  %-16s %-10s %-52.52s %s\n", $2, $3, $4, $5, $6}'
}

cmd_diff() {
    local r targets=("${REPOS[@]}")
    [ $# -gt 0 ] && targets=("$@")
    for r in "${targets[@]}"; do
        [ "$(dirty_count "$r")" -gt 0 ] || continue
        echo "${B}=================== $r ===================${N}"
        g "$r" -c color.ui=always diff HEAD
        g "$r" ls-files --others --exclude-standard | sed "s/^/${G}new file: /;s/\$/${N}/"
    done
}

usage() {
    cat <<EOF
${B}moirai-git${N} - status, commit and release tagging for the 3 Moirai repos

  ./moirai-git [status] [--fetch]   which repos have changes / commits to push
  ./moirai-git commit [repo...]     guided commit (Conventional Commits) per dirty repo
  ./moirai-git diff [repo...]       full diff of uncommitted changes
  ./moirai-git check                compile DTS, check scripts & Buildroot defconfig
  ./moirai-git push                 push commits + tags of all repos (asks first)
  ./moirai-git pull                 fast-forward all repos
  ./moirai-git tag vX.Y.Z ["msg"]   tag a release in all 3 repos (after moirai-bsp.sh build)
  ./moirai-git log [N]              last N commits across all repos

Repos: ${REPOS[*]}   (SDK: $SDK)
EOF
}

case "${1:-status}" in
    status|st)   shift || true; cmd_status "$@" ;;
    commit|ci|c) shift; cmd_commit "$@" ;;
    diff|d)      shift; cmd_diff "$@" ;;
    check)       cmd_check ;;
    push)        cmd_push ;;
    pull)        cmd_pull ;;
    tag)         shift; cmd_tag "$@" ;;
    log)         shift; cmd_log "$@" ;;
    -h|--help|help) usage ;;
    *) usage; exit 1 ;;
esac
