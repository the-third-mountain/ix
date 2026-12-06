SHELL := $(shell command -v bash)
.SHELLFLAGS := -eu -o pipefail -c

CODEX ?= $(shell command -v codex)
CODEX_CODE_MODE_HOST ?=
IX_SH ?= /bin/sh
TOYBOX ?=
BWRAP ?=
SUDO ?= $(if $(filter 0,$(shell id -u)),,sudo)
HOREB_ROOT ?= mnt/horeb
SINAI_ROOT ?= mnt/sinai
CHROOT_COMMAND ?= /bin/sh
SINAI_INIT_ARGS ?= --exec
SINAI_CHAT_ARGS ?=
CONTAINER_HOREB_COMMAND ?= /bin/sh
CONTAINER_SINAI_COMMAND ?= /etc/init --console
CA_CERTS ?= /etc/ssl/certs/ca-certificates.crt
AUTH_ENV := OPENAI_API_KEY,CODEX_API_KEY

TOYBOX_URL := https://landley.net/toybox/downloads/binaries/0.8.15/toybox-x86_64
TOYBOX_SHA256 := 38e03ffd8aead8ca26833e1e5c90a9ea7250f3719c29d779ebff7aa55c9d2dac

define elf_installer
install_elf() { \
		local src="$$1" dst="$$2" libdir="$$3" interp deps name arrow resolved lib; \
		if [[ ! -f "$$src" || ! -x "$$src" ]]; then printf 'Executable missing: %s\n' "$$src" >&2; exit 1; fi; \
		interp=$$(LC_ALL=C readelf -lW "$$src" | sed -n 's/.*Requesting program interpreter: \(.*\)]/\1/p'); \
		case "$$interp" in \
			'') LC_ALL=C ldd "$$src" 2>&1 || true ;; \
			*/ld-musl-*.so.1) deps=$$(LC_ALL=C "$$interp" --list "$$src") ;; \
			*) deps=$$(LC_ALL=C ldd "$$src") ;; \
		esac; \
		stage=$$(mktemp "$$root$$dst.XXXXXX"); \
		trap 'unlink "$$stage"' EXIT; \
		cp -Lv --preserve=mode "$$src" "$$stage"; \
		chmod a-s "$$stage"; \
		if [[ -n "$$interp" ]]; then \
			mkdir -p "$$root$$libdir"; \
			printf '%s\n' "$$deps"; \
			if grep -Eq '=>[[:space:]]+not found' <<< "$$deps"; then exit 1; fi; \
			while read -r name arrow resolved; do \
				lib="$$root$$libdir/$$name"; \
				cp -Lv --remove-destination "$${resolved% (*}" "$$lib"; \
				if [[ -n $$(patchelf --print-rpath "$$lib") ]]; then \
					chmod u+w "$$lib"; \
					patchelf --set-rpath "$$libdir" "$$lib"; \
				fi; \
			done < <(grep -E '^[[:space:]]*[^/[:space:]][^[:space:]]*[[:space:]]+=>[[:space:]]+/' <<< "$$deps"); \
			cp -Lv --remove-destination "$$interp" "$$root$$libdir/$${interp##*/}"; \
			chmod u+w "$$stage"; \
			patchelf --set-interpreter "$$libdir/$${interp##*/}" --force-rpath --set-rpath "$$libdir" "$$stage"; \
		fi; \
		mv -fT "$$stage" "$$root$$dst"; \
		trap - EXIT; \
	};
endef

.PHONY: all build-horeb horeb sinai chroot-horeb chroot-sinai chat-sinai container-horeb container-sinai vm-horeb vm-sinai
all: build-horeb

define populate_root
mkdir -p "$$root"/{bin,lib,etc,home,tmp,dev,proc,run,sys}; \
install -d -m 700 "$$root/home/.codex"; \
cp -L --remove-destination /etc/{resolv.conf,hosts} "$$root/etc/"; \
cp -L --remove-destination "$(CA_CERTS)" "$$root/etc/ca-certificates.crt"; \
uid=$$(id -u); gid=$$(id -g); \
{ printf 'root:x:0:0::/home:%s\n' "$(1)"; \
  if [[ $$uid != 0 ]]; then printf 'ix:x:%s:%s::/home:%s\n' "$$uid" "$$gid" "$(1)"; fi; \
} > "$$root/etc/passwd"; \
{ printf 'root:x:0:\n'; \
  if [[ $$gid != 0 ]]; then printf 'ix:x:%s:\n' "$$gid"; fi; \
} > "$$root/etc/group"
endef

# Use local credentials for chroots only. The image targets exclude Codex state.
define chroot_setup
for device in null:1:3 zero:1:5 full:1:7 random:1:8 urandom:1:9 tty:5:0; do \
	IFS=: read -r name major minor <<< "$$device"; \
	[[ -c "$$root/dev/$$name" ]] || $(SUDO) mknod -m 666 "$$root/dev/$$name" c "$$major" "$$minor"; \
done; \
auth="$${CODEX_HOME:-$$HOME/.codex}/auth.json"; \
if [[ -f "$$auth" && "$$auth" -nt "$$root/home/.codex/auth.json" ]]; then \
	install -m 600 "$$auth" "$$root/home/.codex/auth.json"; \
fi
endef

build-horeb:
	@root="$(HOREB_ROOT)"; $(call populate_root,/bin/sh)
	@toybox="$(HOREB_ROOT)/bin/toybox"; \
	if [[ -n "$(TOYBOX)" ]]; then cp -Lv --remove-destination "$(TOYBOX)" "$$toybox"; \
	elif [[ ! -x "$$toybox" ]]; then \
		[[ $$(uname -m) == x86_64 ]] || { echo 'Set TOYBOX to a static Toybox binary with sh.' >&2; exit 1; }; \
		curl -fsSL '$(TOYBOX_URL)' -o "$$toybox"; \
		hash=$$(sha256sum "$$toybox"); \
		[[ $${hash%% *} == '$(TOYBOX_SHA256)' ]] || { echo 'Toybox checksum mismatch.' >&2; exit 1; }; \
		chmod +x "$$toybox"; \
	fi; \
	if [[ $$(LC_ALL=C readelf -lW "$$toybox") == *'Requesting program interpreter:'* ]]; then \
		echo 'Toybox must be statically linked.' >&2; exit 1; \
	fi; \
	"$$toybox" sh -c 'exit 0'
	@root="$(HOREB_ROOT)"; $(elf_installer) \
	code_mode_host="$(CODEX_CODE_MODE_HOST)"; \
	if [[ -z "$$code_mode_host" ]]; then \
		code_mode_host="$$(dirname "$$(readlink -f "$(CODEX)")")/codex-code-mode-host"; \
		if [[ ! -x "$$code_mode_host" ]]; then \
			printf 'Missing %s. Set CODEX_CODE_MODE_HOST to the helper bundled with your Codex executable.\n' "$$code_mode_host" >&2; \
			exit 1; \
		fi; \
	fi; \
	install_elf "$(CODEX)" /bin/codex /lib; \
	install_elf "$$code_mode_host" /bin/codex-code-mode-host /lib; \
	install_elf "$(IX_SH)" /bin/sh /lib; \
	bwrap="$(BWRAP)"; \
	if [[ -z "$$bwrap" ]]; then \
		bundled="$$(dirname "$$(readlink -f "$(CODEX)")")/codex-resources/bwrap"; \
		if [[ -x "$$bundled" ]]; then bwrap="$$bundled"; else bwrap=$$(command -v bwrap || true); fi; \
	fi; \
	if [[ -n "$$bwrap" ]]; then \
		install_elf "$$bwrap" /bin/bwrap /lib/bwrap; \
	fi; \
	legacy_resources="$$root/bin/codex-resources"; \
	if [[ -d "$$legacy_resources" && ! -L "$$legacy_resources" ]]; then \
		legacy_bwrap="$$legacy_resources/bwrap"; \
		if [[ -f "$$legacy_bwrap" && ! -L "$$legacy_bwrap" ]]; then \
			if [[ -f "$$root/bin/bwrap" && -x "$$root/bin/bwrap" ]]; then \
				unlink "$$legacy_bwrap"; \
			elif [[ ! -e "$$root/bin/bwrap" && ! -L "$$root/bin/bwrap" ]]; then \
				mv -T "$$legacy_bwrap" "$$root/bin/bwrap"; \
			fi; \
		fi; \
		rmdir --ignore-fail-on-non-empty "$$legacy_resources"; \
	fi
	install -m 755 horeb-init.sh "$(HOREB_ROOT)/etc/init"

sinai:
	@root="$(SINAI_ROOT)"; $(call populate_root,/bin/codex)
	@root="$(SINAI_ROOT)"; $(elf_installer) \
	install_elf "$(CODEX)" /bin/codex /lib; \
	src=$$(mktemp); \
	trap 'unlink "$$src"' EXIT; \
	$(CC) $(CPPFLAGS) $(CFLAGS) -O2 -Wall -Wextra -o "$$src" sinai-init.c $(LDFLAGS); \
	(install_elf "$$src" /etc/init /lib/init)

horeb: chroot-horeb

# Pivot the namespace root so Bubblewrap can create its own user namespace.
chroot-horeb: build-horeb
	@root="$(HOREB_ROOT)"; $(chroot_setup)
	$(SUDO) $(if $(SUDO),--preserve-env=$(AUTH_ENV)) unshare --mount --pid --fork --kill-child -- sh -eu -c '\
		root="$$1"; username="$$2"; shift 2; \
		mount --bind "$$root" "$$root"; \
		mount -t proc proc "$$root/proc"; \
		cd "$$root"; \
		pivot_root . .; \
		cd /; \
		/bin/toybox umount -l .; \
		exec /bin/toybox su -p -s /bin/toybox "$$username" env HOME=/home CODEX_HOME=/home/.codex \
			PATH=/bin SHELL=/bin/sh SSL_CERT_FILE=/etc/ca-certificates.crt "$$@"' sh "$(HOREB_ROOT)" \
		$$(if [[ $$(id -u) == 0 ]]; then printf root; else printf ix; fi) $(CHROOT_COMMAND)

# Exec replaces the launcher with the foreground Codex app server as PID 1.
chroot-sinai: sinai
	@root="$(SINAI_ROOT)"; $(chroot_setup)
	$(SUDO) $(if $(SUDO),--preserve-env=$(AUTH_ENV)) env IX_UID=$$(id -u) IX_GID=$$(id -g) \
		unshare --mount --pid --fork --kill-child --mount-proc="$(SINAI_ROOT)/proc" \
		chroot "$(SINAI_ROOT)" /etc/init $(SINAI_INIT_ARGS)

chat-sinai:
	@test -L "$(SINAI_ROOT)/run/codex.sock" || { echo 'Start make chroot-sinai first.' >&2; exit 1; }
	$(SUDO) unshare --mount --pid --fork --kill-child --mount-proc="$(SINAI_ROOT)/proc" env \
		HOME=/home CODEX_HOME=/home/.codex SSL_CERT_FILE=/etc/ca-certificates.crt PATH=/bin \
		"$$(command -v chroot)" --userspec="$$(id -u):$$(id -g)" --groups='' "$(SINAI_ROOT)" \
		/bin/codex --remote unix:///run/codex.sock -C /home $(SINAI_CHAT_ARGS)

container-horeb: build-horeb
	bash container.sh "$(HOREB_ROOT)" $(CONTAINER_HOREB_COMMAND)

container-sinai: sinai
	bash container.sh "$(SINAI_ROOT)" $(CONTAINER_SINAI_COMMAND)

vm-horeb: build-horeb
	bash vm.sh "$(HOREB_ROOT)" $(VM_ARGS)

vm-sinai: sinai
	bash vm.sh "$(SINAI_ROOT)" $(VM_ARGS)
