#!/usr/bin/env bash
#
# Download Firecracker, verify it, and install the binaries into bin/.
#
# Needs no sudo. Idempotent: exits early when the pinned version is already
# installed. Pass --force to reinstall anyway.
#
# The version comes from VERSIONS; the architecture from config/host-profile.env.
#
# Two independent checksum checks are performed:
#   1. the .sha256.txt published alongside the release, against the tarball
#   2. the SHA256SUMS shipped *inside* the tarball, against each binary
# The first catches a corrupted or truncated download. The second catches a
# tarball that is intact but whose contents do not match what upstream built.

set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

load_versions
load_profile

FORCE=0
[ "${1:-}" = "--force" ] && FORCE=1

BIN_DIR="${FCL_ROOT}/bin"
ARCH="${FCL_ARCH}"
BASE_URL="https://github.com/firecracker-microvm/firecracker/releases/download/${FC_VERSION}"
TARBALL="firecracker-${FC_VERSION}-${ARCH}.tgz"

# Binaries installed under unversioned names. Everything else in the release
# stays in the tarball; see the note at the end for what that includes.
INSTALL=(firecracker jailer)

# ------------------------------------------------------------ already done ---

installed_version() {
    [ -x "${BIN_DIR}/firecracker" ] || return 1
    # `firecracker --version` prints e.g. "Firecracker v1.16.1"; take the token
    # starting with v. Captured rather than piped so a non-zero exit from an
    # incompatible binary cannot abort the script.
    local out
    out="$("${BIN_DIR}/firecracker" --version 2>/dev/null || true)"
    [ -n "$out" ] || return 1
    printf '%s\n' "$out" | awk '{for(i=1;i<=NF;i++) if($i ~ /^v[0-9]/) {print $i; exit}}'
}

if [ "$FORCE" -eq 0 ] && CURRENT="$(installed_version)" && [ "$CURRENT" = "$FC_VERSION" ]; then
    info "firecracker ${FC_VERSION} already installed in bin/"
    for b in "${INSTALL[@]}"; do
        [ -x "${BIN_DIR}/${b}" ] || die "bin/${b} is missing — re-run with --force"
    done
    printf '\n%salready up to date.%s\n' "$C_GRN" "$C_OFF"
    exit 0
fi

# ---------------------------------------------------------------- download ---

WORK="$(mktemp -d)"
# shellcheck disable=SC2064
trap "rm -rf '$WORK'" EXIT

info "downloading ${TARBALL}"
curl -fL --progress-bar --retry 3 --retry-delay 2 --max-time 300 \
     -o "${WORK}/${TARBALL}" "${BASE_URL}/${TARBALL}" \
  || die "download failed — check that ${FC_VERSION} exists and supports ${ARCH}"

info "downloading checksum"
curl -fsSL --retry 3 --max-time 60 \
     -o "${WORK}/${TARBALL}.sha256.txt" "${BASE_URL}/${TARBALL}.sha256.txt" \
  || die "checksum download failed"

# ------------------------------------------------------- verify (outer) -----

# sha256sum -c matches on the filename recorded in the checksum file, so it must
# run from the directory holding the tarball.
if ( cd "$WORK" && sha256sum -c "${TARBALL}.sha256.txt" >/dev/null 2>&1 ); then
    info "tarball checksum verified"
else
    err "checksum mismatch for ${TARBALL}"
    err "expected: $(awk '{print $1}' "${WORK}/${TARBALL}.sha256.txt")"
    err "actual:   $(sha256sum "${WORK}/${TARBALL}" | awk '{print $1}')"
    die "refusing to install an unverified binary"
fi

# ------------------------------------------------------------------ extract --

tar -xzf "${WORK}/${TARBALL}" -C "$WORK"

# The archive expands into release-<version>-<arch>/ — derived rather than
# assumed, so a change in upstream's naming surfaces here instead of as a
# confusing "file not found" later.
RELDIR="$(find "$WORK" -maxdepth 1 -type d -name 'release-*' -print -quit)"
[ -n "$RELDIR" ] || die "unexpected archive layout: no release-* directory inside ${TARBALL}"

# ------------------------------------------------------- verify (inner) -----

if [ -f "${RELDIR}/SHA256SUMS" ]; then
    if ( cd "$RELDIR" && sha256sum -c --quiet SHA256SUMS >/dev/null 2>&1 ); then
        info "per-binary checksums verified"
    else
        die "SHA256SUMS inside the tarball does not match its contents"
    fi
else
    warn "no SHA256SUMS inside the tarball — only the outer checksum was verified"
fi

# ------------------------------------------------------------------ install --

mkdir -p "$BIN_DIR"
for b in "${INSTALL[@]}"; do
    src="${RELDIR}/${b}-${FC_VERSION}-${ARCH}"
    [ -f "$src" ] || die "expected binary not in archive: $(basename "$src")"
    install -m 0755 "$src" "${BIN_DIR}/${b}"
    info "installed bin/${b}"
done

# ------------------------------------------------------------------- verify --

printf '\n'
FAILED=0
for b in "${INSTALL[@]}"; do
    out="$("${BIN_DIR}/${b}" --version 2>/dev/null || true)"
    if printf '%s' "$out" | grep -qF "$FC_VERSION"; then
        info "$(printf '%s' "$out" | head -1)"
    else
        err "bin/${b} did not report ${FC_VERSION}: ${out:-<no output>}"
        FAILED=1
    fi
done
[ "$FAILED" -eq 0 ] || die "installed binaries failed verification"

# Firecracker runs unprivileged, but it does need /dev/kvm. Checked here so the
# first failure is a clear message rather than an opaque error at boot time.
if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
    info "/dev/kvm accessible — firecracker can run unprivileged"
else
    warn "/dev/kvm is not accessible; run 'make preflight' for the fix"
fi

printf '\n%sdone.%s  next: make artifacts\n' "$C_GRN" "$C_OFF"
printf '%s' "$C_DIM"
cat <<EOF

The release archive also contains, not installed here:
  snapshot-editor, rebase-snap    snapshot tooling, needed in Phase 3
  cpu-template-helper, T2/C3/...  CPU templates, for cross-host snapshots
  seccompiler-bin, seccomp-filter default seccomp policy source
  firecracker_spec-*.yaml         the OpenAPI spec for the REST API
Re-run with --force to fetch the archive again.
EOF
printf '%s' "$C_OFF"
