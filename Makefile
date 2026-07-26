# firecracker-lambda
#
# Every target maps to one script in scripts/ or one crate in crates/.
# Targets belonging to stages that are not built yet say so and exit non-zero,
# naming the stage that owns them.

SHELL := /usr/bin/env bash
.DEFAULT_GOAL := help

SLOT    ?= 0
RUNTIME ?= rust-static
PAYLOAD ?= {}
LEVELS  ?= 1,2

S := scripts

# Print what a not-yet-implemented target will do.
# $(1) stage letter, $(2) unused, $(3) what it will produce
define pending
	@printf '\033[33mnot built yet\033[0m — Stage $(1)\n'; \
	 printf '  will produce: $(3)\n'; \
	 exit 1
endef

## help: list targets
help:
	@printf '\033[1mfirecracker-lambda\033[0m\n\n'
	@grep -E '^## ' $(MAKEFILE_LIST) | sed 's/^## //' \
	  | awk '{i=index($$0,": "); \
	          printf "  \033[36m%-17s\033[0m %s\n", substr($$0,1,i-1), substr($$0,i+2)}'
	@printf '\nvariables: SLOT=%s RUNTIME=%s\n' '$(SLOT)' '$(RUNTIME)'
	@printf 'start with: \033[1mmake preflight\033[0m\n'

# ------------------------------------------------------------- Stage A -----

## preflight: check this host can run Firecracker; write config/host-profile.env
preflight:
	@$(S)/00-preflight.sh

# ------------------------------------------------------------- Stage B -----

## deps: install host packages and enable ip_forward (sudo)
deps:
	@$(S)/01-install-host-deps.sh

## toolchain: install the pinned Rust toolchain and musl target
toolchain:
	@$(S)/02-install-toolchain.sh

# ------------------------------------------------------------- Stage C -----

## firecracker: download and verify the Firecracker binary into bin/
firecracker:
	@$(S)/03-fetch-firecracker.sh

# ------------------------------------------------------------- Stage D -----

## artifacts: fetch the guest kernel and build the rust rootfs image
artifacts:
	@$(S)/04-build-rootfs.sh rust

## artifacts-python: build the python rootfs image as well (sudo — needs chroot)
artifacts-python:
	@$(S)/04-build-rootfs.sh python

# ------------------------------------------------------------- Stage E -----

## net-up: create the TAP device and NAT rules for SLOT (sudo; OWNER=uid for jails)
net-up:
	@$(S)/05-net-up.sh $(SLOT) $(if $(OWNER),--owner $(OWNER),)

## net-down: remove the TAP device and every rule it added for SLOT (sudo)
net-down:
	@$(S)/06-net-down.sh $(SLOT)

## net-down-all: tear down every slot found on the host (sudo)
net-down-all:
	@$(S)/06-net-down.sh --all

# ------------------------------------------------------------- Stage F -----

## run: boot a microVM in SLOT (foreground; add DETACH=1 for background)
run:
	@$(S)/07-run-vm.sh $(SLOT) --runtime $(RUNTIME) $(if $(DETACH),--detach,)

## stop: terminate the microVM in SLOT
stop:
	@$(S)/07-run-vm.sh $(SLOT) --stop

## vm-config: generate and print the config for SLOT without booting
vm-config:
	@$(S)/07-run-vm.sh $(SLOT) --runtime $(RUNTIME) --config-only

# ------------------------------------------------------------- Stage G -----

## invoke: send one invocation to SLOT with PAYLOAD
invoke:
	@$(S)/08-invoke.sh $(SLOT) '$(PAYLOAD)'

## ping: health-check the agent in SLOT
ping:
	@$(S)/08-invoke.sh $(SLOT) --ping

# ------------------------------------------------------------- Stage H -----

## daemon: run the control plane on :8080
daemon:
	@cargo build --release -p fcl-controlplane
	@./target/release/fcl-controlplane --root .

## bench: concurrent cold boots (needs a TAP per slot: make net-up SLOT=n)
bench:
	@cargo build --release -p fcl-bench
	@./target/release/fcl-bench --root . --levels $(LEVELS)

# ------------------------------------------------------- Phase 2: jailer ----

## jail-boot: boot SLOT under jailer — chroot, uid drop, cgroup (sudo)
jail-boot:
	@$(S)/10-jail-boot.sh $(SLOT) --runtime $(RUNTIME) $(if $(DETACH),--detach,)

## jail-stop: stop the jailed microVM in SLOT and remove its jail (sudo)
jail-stop:
	@$(S)/10-jail-boot.sh $(SLOT) --stop

## jail-inspect: show the jail contents and ownership for SLOT (sudo)
jail-inspect:
	@$(S)/10-jail-boot.sh $(SLOT) --inspect

# ----------------------------------------------------------- verification ---

## verify-isolation: assert the seven trust-model invariants (needs net-up SLOT)
verify-isolation:
	@$(S)/09-verify-isolation.sh $(SLOT)

## clean: remove run state and report anything that leaked
clean:
	@rm -rf run/slot*
	@printf 'checking for leaks…\n'
	@out=$$(pgrep -a firecracker || true); \
	 if [ -n "$$out" ]; then printf '  \033[31morphan firecracker processes:\033[0m\n%s\n' "$$out"; \
	 else printf '  no orphan processes\n'; fi
	@out=$$(ip -o link show 2>/dev/null | grep -o 'fc-tap[0-9]*' || true); \
	 if [ -n "$$out" ]; then printf '  \033[31mleftover tap devices:\033[0m %s\n' "$$out"; \
	    printf '  remove with: make net-down SLOT=<n>\n'; \
	 else printf '  no leftover tap devices\n'; fi

## distclean: clean, plus remove downloaded artifacts and binaries
distclean: clean
	@rm -rf artifacts/* bin/* target
	@printf 'removed artifacts, binaries and build output\n'

.PHONY: help preflight deps toolchain firecracker artifacts net-up net-down \
        run stop vm-config invoke ping daemon bench verify-isolation clean distclean \
        jail-boot jail-stop jail-inspect \
        net-down-all artifacts-python
