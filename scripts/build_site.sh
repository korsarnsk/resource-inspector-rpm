#!/bin/bash
# build_site.sh — build the GitHub Pages artifact of the public RPM repository.
#
# Runs in .github/workflows/pages.yml on every published release (and on
# manual dispatch). Input is the GitHub release index:
#
#     gh api --paginate --slurp "repos/$GH_REPO/releases?per_page=100" | jq 'add' > releases.json
#
# Output is the site directory: the static files from --static plus
#
#     el{8,9}/{stock,cpanel}/x86_64/{resource-inspector-*.rpm, repodata/}
#     manifest.json
#
# Strict mode: any anomaly (incomplete release, checksum/signature mismatch,
# unknown file name, inconsistent URLs, non-empty --site) exits non-zero so
# the previously deployed site stays untouched. The only non-error is an empty
# release set: the static site is published with empty channels and
# manifest.json `releases: []` (right after the first static sync).
#
#   1. select releases: !draft && !prerelease && tag ^vX.Y.Z-N$, newest KEEP by
#      `sort -V` (published releases with other tags: warning + skip; none
#      left: static-only site, exit 0);
#   2. exactly 4 binary RPM + 4 .rpm.sha256 assets with the names derived from
#      the tag; `sha256sum -c`; API asset `digest` (sha256:<hex>), when present;
#   3. signature gate: every RPM verifies against the RPM-GPG-KEY-* file from
#      --static (`rpm --checksig` in a temporary rpmdb with the key imported);
#   4. channels by file name:
#      resource-inspector-<V>-<R>[.cpanel].el{8,9}.x86_64.rpm → el<N>/<stock|cpanel>/x86_64/
#   5. createrepo_c per channel + self-check (package count in the primary
#      metadata, gzip or zstd — see "Metadata compression" below);
#   6. README.md, index.html, *.repo and RPM-GPG-KEY-* copied to the site root;
#      --pages-base-url must prefix every baseurl=/gpgkey= of the .repo files,
#      be present in README/index.html, and README/index.html must carry the
#      signing key fingerprint;
#   7. manifest.json (schema 1).
#
# Metadata compression: el8/el9 dnf read gzipped metadata, so the primary/
# filelists/other files are forced to gzip. createrepo_c 0.x does that by
# default (`--compress-type` only names the compression of additional metadata);
# since createrepo_c 1.0 (createrepo-c 1.2.1 on ubuntu-latest) the default became
# zstd and only `--general-compress-type` covers primary/filelists/other. The
# flag is chosen from `--help`; the value is `gz` (both versions reject "gzip"
# with "Unknown/Unsupported compression type" despite their help text). The
# self-check reads whatever appeared — `*primary*.xml.gz` via gzip, `*.xml.zst`
# via the zstd CLI — so a zstd primary is verified, not silently missed.
#
# Test overrides (the defaults are the real tools):
#   CREATEREPO_BIN    command run as `<bin> --checksum sha256 --database
#                     <--general-compress-type gz | --compress-type gz> <dir>`;
#                     its `--help` decides which flag (see above)
#   RPM_CHECKSIG_BIN  command run as `<bin> <rpm>`; must print "digests signatures OK" (rc 0).
#                     Skips the temporary rpmdb + key import; the key file must still be
#                     a real PGP public key block.
#   GPG_BIN           gpg used for --show-keys (fingerprint for manifest.json)
#   CURL_BIN          curl used for asset downloads
#
# Usage:
#   bash scripts/build_site.sh --releases-json releases.json --downloads DIR --site DIR \
#        --static DIR [--keep N] [--pages-base-url URL]
#        [--createrepo-bin BIN] [--rpm-checksig-bin BIN] [--gpg-bin BIN] [--curl-bin BIN]
#
# Assets already present under --downloads/<tag>/<name> are reused (resume);
# everything is re-verified by checksum, digest and signature on every run.

set -euo pipefail

KEEP="${KEEP:-3}"
RELEASES_JSON=""
DOWNLOADS=""
SITE=""
STATIC=""
PAGES_BASE_URL=""
CREATEREPO_BIN="${CREATEREPO_BIN:-createrepo_c}"
RPM_CHECKSIG_BIN="${RPM_CHECKSIG_BIN:-}"
GPG_BIN="${GPG_BIN:-gpg}"
CURL_BIN="${CURL_BIN:-curl}"

TAG_RE='^v[0-9]+\.[0-9]+\.[0-9]+-[0-9]+$'
RPM_RE='^resource-inspector-([0-9]+\.[0-9]+\.[0-9]+)-([0-9]+)(\.cpanel)?\.(el[89])\.x86_64\.rpm$'
CHANNELS=( el8/cpanel el8/stock el9/cpanel el9/stock )

info() { echo "build_site: $*"; }
warn() { echo "build_site: WARNING: $*" >&2; }
die()  { echo "build_site: ERROR: $*" >&2; exit 1; }

usage() {
    # shellcheck disable=SC2016
    sed -n '2,/^set -euo pipefail/{/^set -euo pipefail/!p;}' "$0" | sed -e 's/^# \?//'
}

while [[ $# -gt 0 ]]; do
    arg="$1"
    case "$arg" in
        --releases-json=*)   RELEASES_JSON="${arg#*=}" ;;
        --releases-json)     RELEASES_JSON="${2:-}"; shift ;;
        --downloads=*)       DOWNLOADS="${arg#*=}" ;;
        --downloads)         DOWNLOADS="${2:-}"; shift ;;
        --site=*)            SITE="${arg#*=}" ;;
        --site)              SITE="${2:-}"; shift ;;
        --static=*)          STATIC="${arg#*=}" ;;
        --static)            STATIC="${2:-}"; shift ;;
        --keep=*)            KEEP="${arg#*=}" ;;
        --keep)              KEEP="${2:-}"; shift ;;
        --pages-base-url=*)  PAGES_BASE_URL="${arg#*=}" ;;
        --pages-base-url)    PAGES_BASE_URL="${2:-}"; shift ;;
        --createrepo-bin=*)  CREATEREPO_BIN="${arg#*=}" ;;
        --createrepo-bin)    CREATEREPO_BIN="${2:-}"; shift ;;
        --rpm-checksig-bin=*) RPM_CHECKSIG_BIN="${arg#*=}" ;;
        --rpm-checksig-bin)  RPM_CHECKSIG_BIN="${2:-}"; shift ;;
        --gpg-bin=*)         GPG_BIN="${arg#*=}" ;;
        --gpg-bin)           GPG_BIN="${2:-}"; shift ;;
        --curl-bin=*)        CURL_BIN="${arg#*=}" ;;
        --curl-bin)          CURL_BIN="${2:-}"; shift ;;
        --help|-h)           usage; exit 0 ;;
        -*) echo "build_site: ERROR: unknown argument: $arg" >&2; usage >&2; exit 1 ;;
        *)  echo "build_site: ERROR: unexpected positional argument: $arg" >&2; exit 1 ;;
    esac
    shift
done

# ── Arguments and tools ────────────────────────────────────────────────────
[[ -n "$RELEASES_JSON" ]] || die "--releases-json is required"
[[ -n "$DOWNLOADS" ]]     || die "--downloads is required"
[[ -n "$SITE" ]]          || die "--site is required"
[[ -n "$STATIC" ]]        || die "--static is required"
[[ -n "$PAGES_BASE_URL" ]] || die "--pages-base-url is required"
[[ "$KEEP" =~ ^[1-9][0-9]*$ ]] || die "--keep must be a positive integer (got: '$KEEP')"
PAGES_BASE_URL="${PAGES_BASE_URL%/}"
[[ "$PAGES_BASE_URL" =~ ^https?:// ]] || die "--pages-base-url must be an http(s) URL (got: '$PAGES_BASE_URL')"
[[ -f "$RELEASES_JSON" ]] || die "releases json not found: $RELEASES_JSON"
[[ -d "$STATIC" ]]        || die "--static is not a directory: $STATIC"
if [[ -d "$SITE" && -n "$(ls -A "$SITE")" ]]; then
    die "--site must be empty (got non-empty directory: $SITE)"
fi
for tool in jq sha256sum sort gzip "$CURL_BIN" "$CREATEREPO_BIN" "$GPG_BIN"; do
    command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool"
done
if [[ -z "$RPM_CHECKSIG_BIN" ]]; then
    for tool in rpmdb rpm; do
        command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool"
    done
fi
mkdir -p "$SITE" "$DOWNLOADS"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/build_site.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# ── 6a. Static files: presence, key, URL consistency ───────────────────────
[[ -f "$STATIC/README.md" ]] || die "README.md missing in --static"
[[ -f "$STATIC/index.html" ]] || die "index.html missing in --static"
REPO_FILES=( "$STATIC"/*.repo )
[[ -e "${REPO_FILES[0]}" ]] || die "no *.repo files in --static"
KEY_FILES=( "$STATIC"/RPM-GPG-KEY-* )
[[ ${#KEY_FILES[@]} -eq 1 && -f "${KEY_FILES[0]}" ]] \
    || die "exactly one RPM-GPG-KEY-* file expected in --static (found ${#KEY_FILES[@]})"
KEY_FILE="${KEY_FILES[0]}"
# anchored: the placeholder file mentions the header in a comment
grep -q '^-----BEGIN PGP PUBLIC KEY BLOCK-----' "$KEY_FILE" \
    || die "$KEY_FILE is still a placeholder (no PGP public key block) — export the public signing key first"
grep -q 'PRIVATE KEY BLOCK' "$KEY_FILE" && die "$KEY_FILE contains a PRIVATE KEY BLOCK"
for f in "${REPO_FILES[@]}" "$STATIC/README.md" "$STATIC/index.html"; do
    grep -q 'PRIVATE KEY BLOCK' "$f" && die "private key material in $f"
done

# Every baseurl=/gpgkey= of every .repo must live under --pages-base-url.
GPG_KEY_URL=""
while IFS= read -r url; do
    [[ "$url" == "$PAGES_BASE_URL"/* ]] \
        || die "URL '$url' does not start with --pages-base-url '$PAGES_BASE_URL' (static .repo files out of sync?)"
done < <(grep -hE '^(baseurl|gpgkey)=' "${REPO_FILES[@]}" | cut -d= -f2-)
mapfile -t _keyurls < <(grep -hE '^gpgkey=' "${REPO_FILES[@]}" | cut -d= -f2- | sort -u)
[[ ${#_keyurls[@]} -eq 1 ]] || die "gpgkey= differs between .repo files"
GPG_KEY_URL="${_keyurls[0]}"
grep -qF "$PAGES_BASE_URL" "$STATIC/README.md" || die "README.md does not reference $PAGES_BASE_URL"
grep -qF "$PAGES_BASE_URL" "$STATIC/index.html" || die "index.html does not reference $PAGES_BASE_URL"

KEY_FPR="$("$GPG_BIN" --show-keys --with-colons "$KEY_FILE" 2>/dev/null | awk -F: '$1 == "fpr" { print $10; exit }')"
[[ "$KEY_FPR" =~ ^[0-9A-F]{40}$ ]] || die "cannot read the signing key fingerprint from $KEY_FILE"
for f in README.md index.html; do
    if grep -qiF 'PLACEHOLDER' "$STATIC/$f"; then
        die "$f still carries the fingerprint PLACEHOLDER — publish the signing key fingerprint $KEY_FPR and sync"
    fi
    found=0
    while IFS= read -r fpr; do
        [[ "${fpr// /}" == "$KEY_FPR" ]] && found=1
    done < <(grep -oE '([0-9A-Fa-f]{4} ?){10}' "$STATIC/$f" || true)
    (( found == 1 )) || die "$f does not list the signing key fingerprint $KEY_FPR"
done
info "signing key ${KEY_FPR:0:8}… verified against README.md/index.html"

# ── 1. Select releases ─────────────────────────────────────────────────────
jq -e 'type == "array"' "$RELEASES_JSON" >/dev/null || die "releases json must be an array"
mapfile -t TAGS < <(jq -r '.[] | select(.draft != true and .prerelease != true) | .tag_name // empty' "$RELEASES_JSON")
VALID_TAGS=()
for tag in "${TAGS[@]}"; do
    if [[ "$tag" =~ $TAG_RE ]]; then
        VALID_TAGS+=( "$tag" )
    else
        warn "published release '$tag': tag does not match vX.Y.Z-N — skipped"
    fi
done
SELECTED_TAGS=()
if (( ${#VALID_TAGS[@]} == 0 )); then
    # Not an error: the static site must be publishable before the first release.
    info "no published release with a vX.Y.Z-N tag yet — static site with empty channels (manifest releases: [])"
else
    mapfile -t SORTED_TAGS < <(printf '%s\n' "${VALID_TAGS[@]}" | sort -Vr)
    SELECTED_TAGS=( "${SORTED_TAGS[@]:0:$KEEP}" )
    if (( ${#SORTED_TAGS[@]} > ${#SELECTED_TAGS[@]} )); then
        info "${#SORTED_TAGS[@]} published releases, keeping the newest ${#SELECTED_TAGS[@]}"
    fi
    info "selected: ${SELECTED_TAGS[*]}"
fi

# ── 2. Assets: names, download, checksums, digests ─────────────────────────
declare -A REL_DIR=()       # tag → downloads/<tag>
declare -A REL_RPMS=()      # tag → space-separated rpm names
for tag in "${SELECTED_TAGS[@]}"; do
    [[ "$tag" =~ ^v([0-9]+\.[0-9]+\.[0-9]+)-([0-9]+)$ ]]
    ver="${BASH_REMATCH[1]}"; rel="${BASH_REMATCH[2]}"
    expected=()
    for dist in el8 el9; do
        for variant in "" ".cpanel"; do
            expected+=( "resource-inspector-${ver}-${rel}${variant}.${dist}.x86_64.rpm" )
        done
    done
    rel_json="$(jq -c --arg t "$tag" '[.[] | select(.tag_name == $t)] | first' "$RELEASES_JSON")"
    [[ "$rel_json" != "null" ]] || die "release $tag vanished from releases json"
    mapfile -t names < <(jq -r '.assets[].name' <<<"$rel_json")
    for name in "${names[@]}"; do
        [[ "$name" == *.src.rpm ]] && die "release $tag carries a source RPM asset: $name"
        if [[ "$name" == *.rpm.sha256 ]]; then
            base="${name%.sha256}"
        elif [[ "$name" == *.rpm ]]; then
            base="$name"
        else
            base=""
        fi
        ok=0
        if [[ -n "$base" ]]; then
            for e in "${expected[@]}"; do [[ "$base" == "$e" ]] && ok=1; done
        fi
        (( ok == 1 )) || die "release $tag: unexpected asset '$name' (expected 4 binary RPM + 4 .rpm.sha256)"
    done
    for e in "${expected[@]}" "${expected[@]/%/.sha256}"; do
        found=0
        for name in "${names[@]}"; do [[ "$name" == "$e" ]] && found=1; done
        (( found == 1 )) || die "release $tag: incomplete — asset '$e' missing"
    done

    dir="$DOWNLOADS/$tag"
    mkdir -p "$dir"
    for name in "${names[@]}"; do
        [[ -s "$dir/$name" ]] && continue   # resume: already downloaded, verified below
        url="$(jq -r --arg n "$name" '.assets[] | select(.name == $n) | .browser_download_url // empty' <<<"$rel_json")"
        [[ -n "$url" ]] || die "release $tag: asset $name has no browser_download_url"
        info "downloading $tag/$name"
        "$CURL_BIN" -fsSL --retry 3 --retry-delay 2 -o "$dir/.$name.part" "$url"
        mv "$dir/.$name.part" "$dir/$name"
    done
    for e in "${expected[@]}"; do
        (cd "$dir" && sha256sum --quiet -c "$e.sha256") \
            || die "release $tag: sha256 mismatch for $e"
        actual="sha256:$(sha256sum "$dir/$e" | cut -d' ' -f1)"
        digest="$(jq -r --arg n "$e" '.assets[] | select(.name == $n) | .digest // empty' <<<"$rel_json")"
        if [[ -n "$digest" && "$digest" != "$actual" ]]; then
            die "release $tag: API digest of $e ($digest) does not match the downloaded file ($actual)"
        fi
    done
    REL_DIR["$tag"]="$dir"
    REL_RPMS["$tag"]="${expected[*]}"
    info "$tag: 4 RPM + 4 sha256 verified"
done

# ── 3. Signature gate ──────────────────────────────────────────────────────
RPMDB=""
if [[ -z "$RPM_CHECKSIG_BIN" ]]; then
    RPMDB="$WORK/rpmdb"
    rpmdb --initdb --dbpath "$RPMDB"
    rpm --import --dbpath "$RPMDB" "$KEY_FILE" || die "cannot import $KEY_FILE into the temporary rpmdb"
fi
for tag in "${SELECTED_TAGS[@]}"; do
    for name in ${REL_RPMS["$tag"]}; do
        rpm_file="${REL_DIR["$tag"]}/$name"
        out="" rc=0
        if [[ -n "$RPM_CHECKSIG_BIN" ]]; then
            out="$("$RPM_CHECKSIG_BIN" "$rpm_file" 2>&1)" || rc=$?
        else
            out="$(rpm --checksig --dbpath "$RPMDB" "$rpm_file" 2>&1)" || rc=$?
        fi
        (( rc == 0 )) && [[ "$out" == *"digests signatures OK"* ]] \
            || die "not signed with the repository key (needs 'digests signatures OK'): $tag/$name → ${out:0:300}"
    done
done
info "signatures OK for $(( ${#SELECTED_TAGS[@]} * 4 )) packages"

# ── 4. Channels ────────────────────────────────────────────────────────────
declare -A CHANNEL_COUNT=()
for ch in "${CHANNELS[@]}"; do
    mkdir -p "$SITE/$ch/x86_64"
    CHANNEL_COUNT["$ch"]=0
done
for tag in "${SELECTED_TAGS[@]}"; do
    for name in ${REL_RPMS["$tag"]}; do
        [[ "$name" =~ $RPM_RE ]] || die "unrecognised package name: $name"
        variant="stock"; [[ -n "${BASH_REMATCH[3]}" ]] && variant="cpanel"
        ch="${BASH_REMATCH[4]}/$variant"
        cp -f "${REL_DIR["$tag"]}/$name" "$SITE/$ch/x86_64/$name"
        CHANNEL_COUNT["$ch"]=$(( ${CHANNEL_COUNT["$ch"]} + 1 ))
    done
done

# ── 5. repodata per channel + self-check ───────────────────────────────────
# Metadata must stay gzip-compressed (el8/el9 dnf). createrepo_c 0.x gzips
# primary/filelists/other by default and `--compress-type` only names the
# compression of additional metadata; since createrepo_c 1.0 (createrepo-c
# 1.2.1 on ubuntu-latest) the default became zstd and only
# `--general-compress-type` covers primary/filelists/other — chosen via --help.
# The value is `gz`, not `gzip`: both versions reject "gzip" with
# "Unknown/Unsupported compression type" despite their help text.
CREATEREPO_ARGS=(--checksum sha256 --database)
if "$CREATEREPO_BIN" --help 2>&1 | grep -q -- '--general-compress-type'; then
    CREATEREPO_ARGS+=(--general-compress-type gz)
else
    CREATEREPO_ARGS+=(--compress-type gz)
fi
info "createrepo: $CREATEREPO_BIN ${CREATEREPO_ARGS[*]}"
for ch in "${CHANNELS[@]}"; do
    "$CREATEREPO_BIN" "${CREATEREPO_ARGS[@]}" "$SITE/$ch/x86_64" \
        || die "createrepo failed for channel $ch"
    [[ -f "$SITE/$ch/x86_64/repodata/repomd.xml" ]] || die "repomd.xml missing for channel $ch"
    # The primary metadata as it was actually written: gzip (the intended
    # output) or zstd (createrepo_c >= 1.0 default). `find … -print -quit`
    # instead of an `ls` glob — a failed glob would exit 2 silently under pipefail.
    primary="$(find "$SITE/$ch/x86_64/repodata" -maxdepth 1 -type f \
        \( -name '*primary*.xml.gz' -o -name '*primary*.xml.zst' \) -print -quit 2>/dev/null || true)"
    [[ -n "$primary" ]] || die "primary metadata (*primary*.xml.gz | *.xml.zst) missing for channel $ch"
    case "$primary" in
        *.xml.zst)
            command -v zstd >/dev/null 2>&1 || die "zstd is required to read ${primary#$SITE/}"
            listed="$(zstd -dc -- "$primary" | grep -c '<package ' || true)" ;;
        *)
            listed="$(gzip -dc -- "$primary" | grep -c '<package ' || true)" ;;
    esac
    (( listed == ${CHANNEL_COUNT["$ch"]} )) \
        || die "channel $ch: repodata lists $listed packages, directory holds ${CHANNEL_COUNT["$ch"]}"
    info "channel $ch: ${CHANNEL_COUNT["$ch"]} package(s), repodata OK (${primary##*/})"
done

# ── 6b. Static files into the site root ────────────────────────────────────
cp -f "$STATIC/README.md" "$STATIC/index.html" "$SITE/"
cp -f "${REPO_FILES[@]}" "$SITE/"
cp -f "$KEY_FILE" "$SITE/"

# ── 7. manifest.json ───────────────────────────────────────────────────────
mkdir -p "$WORK/manifest"
idx=0
for tag in "${SELECTED_TAGS[@]}"; do
    [[ "$tag" =~ ^v([0-9]+\.[0-9]+\.[0-9]+)-([0-9]+)$ ]]
    ver="${BASH_REMATCH[1]}"; rel="${BASH_REMATCH[2]}"
    rel_json="$(jq -c --arg t "$tag" '[.[] | select(.tag_name == $t)] | first' "$RELEASES_JSON")"
    targets='{}'
    for name in ${REL_RPMS["$tag"]}; do
        [[ "$name" =~ $RPM_RE ]]
        cpanel="${BASH_REMATCH[3]}"; dist="${BASH_REMATCH[4]}"
        variant="stock"; [[ -n "$cpanel" ]] && variant="cpanel"
        rpm_file="${REL_DIR["$tag"]}/$name"
        target="$(jq -n \
            --arg file "$name" \
            --arg nvr "resource-inspector-${BASH_REMATCH[1]}-${BASH_REMATCH[2]}${cpanel}.${dist}" \
            --arg sha256 "$(sha256sum "$rpm_file" | cut -d' ' -f1)" \
            --argjson size "$(stat -c %s "$rpm_file")" \
            '{file: $file, nvr: $nvr, sha256: $sha256, size: $size}')"
        targets="$(jq -c --arg ch "$dist/$variant" --argjson t "$target" '. + {($ch): $t}' <<<"$targets")"
    done
    jq -n \
        --arg tag "$tag" --arg version "$ver" --arg release "$rel" \
        --arg published_at "$(jq -r '.published_at // ""' <<<"$rel_json")" \
        --arg url "$(jq -r '.html_url // ""' <<<"$rel_json")" \
        --argjson targets "$targets" \
        '{tag: $tag, version: $version, release: $release, published_at: $published_at, url: $url, targets: $targets}' \
        > "$WORK/manifest/$(printf '%03d' "$idx")-$tag.json"
    idx=$(( idx + 1 ))
done
releases_json="[]"
if (( ${#SELECTED_TAGS[@]} > 0 )); then
    releases_json="$(jq -s '.' "$WORK"/manifest/*.json)"
fi
jq -n \
    --arg generated_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --argjson keep "$KEEP" \
    --arg gpg_key_url "$GPG_KEY_URL" \
    --arg gpg_fingerprint "$KEY_FPR" \
    --argjson channels "$(printf '%s\n' "${CHANNELS[@]}" | jq -R . | jq -s .)" \
    --argjson releases "$releases_json" \
    '{schema: 1, package: "resource-inspector", generated_at: $generated_at, keep: $keep,
      gpg_key_url: $gpg_key_url, gpg_fingerprint: $gpg_fingerprint, channels: $channels, releases: $releases}' \
    > "$SITE/manifest.json"

# GitHub Pages hard limit is 1 GiB per site.
site_bytes="$(du -sb "$SITE" | cut -f1)"
(( site_bytes < 1073741824 )) || die "site is $(( site_bytes / 1048576 )) MiB — above the 1 GiB GitHub Pages limit"

info "site ready: $SITE ($(( site_bytes / 1048576 )) MiB, $(find "$SITE" -name '*.rpm' | wc -l) RPM, keep=$KEEP)"
exit 0
