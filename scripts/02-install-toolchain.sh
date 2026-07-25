#!/usr/bin/env bash
#
# Install the pinned Rust toolchain and the musl target for this architecture.
#
# Needs no sudo — rustup installs into ~/.cargo and ~/.rustup.
# Idempotent: does nothing if the toolchain and target are already present.
#
# The version comes from VERSIONS and must match rust-toolchain.toml. Guest
# binaries link statically against musl, because the minimal rootfs contains no
# dynamic loader — a dynamically linked agent makes the guest kernel panic with
# "Attempted to kill init" and no way to see why.

set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

load_versions
load_profile

TARGET="${FCL_ARCH}-unknown-linux-musl"

# ---------------------------------------------------------------- rustup ----

if ! command -v rustup >/dev/null 2>&1; then
    err "rustup is not installed"
    err "install it with:"
    err "  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y"
    err "  source \"\$HOME/.cargo/env\""
    exit 1
fi

info "rustup $(rustup --version 2>/dev/null | awk 'NR==1{print $2}')"

# ------------------------------------------------------------- toolchain ----

# Matched with a trailing delimiter so that "1.9" cannot match "1.97.1".
if rustup toolchain list 2>/dev/null | grep -qE "^${RUST_VERSION}(-|[[:space:]]|$)"; then
    info "toolchain ${RUST_VERSION} already installed"
else
    info "installing toolchain ${RUST_VERSION}"
    rustup toolchain install "${RUST_VERSION}" --profile minimal --no-self-update
fi

# ---------------------------------------------------------------- target ----

# Queried against the pinned toolchain specifically. Without --toolchain, rustup
# answers for whichever toolchain is active, which is not necessarily the one
# rust-toolchain.toml will select for a build.
if rustup target list --toolchain "${RUST_VERSION}" --installed 2>/dev/null \
     | grep -qx "${TARGET}"; then
    info "target ${TARGET} already installed"
else
    info "installing target ${TARGET}"
    rustup target add "${TARGET}" --toolchain "${RUST_VERSION}"
fi

# ------------------------------------------------------------ components ----

for comp in rustfmt clippy; do
    if rustup component list --toolchain "${RUST_VERSION}" --installed 2>/dev/null \
         | grep -q "^${comp}"; then
        info "component ${comp} present"
    else
        info "installing component ${comp}"
        rustup component add "${comp}" --toolchain "${RUST_VERSION}" || \
            warn "${comp} unavailable for ${RUST_VERSION} — not fatal"
    fi
done

# ---------------------------------------------------------------- verify ----

printf '\n'

# rust-toolchain.toml pins the version; confirm the repository actually resolves
# to it rather than to some other default that happens to be installed.
RESOLVED="$(cd "$FCL_ROOT" && rustc --version 2>/dev/null | awk '{print $2}')"
if [ "$RESOLVED" = "$RUST_VERSION" ]; then
    info "workspace resolves to rustc ${RESOLVED}"
else
    err "workspace resolves to rustc ${RESOLVED}, expected ${RUST_VERSION}"
    err "check that rust-toolchain.toml and VERSIONS agree"
    exit 1
fi

if rustup target list --toolchain "${RUST_VERSION}" --installed | grep -qx "${TARGET}"; then
    info "static target ${TARGET} ready"
else
    die "target ${TARGET} failed to install"
fi

printf '\n%sdone.%s  next: make firecracker\n' "$C_GRN" "$C_OFF"
