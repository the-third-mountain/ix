SHELL := $(shell command -v bash)
.SHELLFLAGS := -eu -o pipefail -c

CODEX ?= $(shell command -v codex)
TOYBOX ?=
BWRAP ?=
SUDO ?= $(if $(filter 0,$(shell id -u)),,sudo)
CHROOT_COMMAND ?= /bin/sh
CA_CERTS ?= /etc/ssl/certs/ca-certificates.crt
AUTH_ENV := OPENAI_API_KEY,CODEX_API_KEY

TOYBOX_URL := https://landley.net/toybox/downloads/binaries/0.8.15/toybox-x86_64
TOYBOX_SHA256 := 38e03ffd8aead8ca26833e1e5c90a9ea7250f3719c29d779ebff7aa55c9d2dac

.PHONY: all chroot
all:
	mkdir -pv mnt/{bin,lib,etc,home,tmp}
	@if [[ -n "$(TOYBOX)" ]]; then cp -Lv --remove-destination "$(TOYBOX)" mnt/bin/toybox; \
	elif [[ ! -x mnt/bin/toybox ]]; then \
		[[ $$(uname -m) == x86_64 ]] || { echo 'Set TOYBOX to a static Toybox binary with sh.' >&2; exit 1; }; \
		curl -fsSL '$(TOYBOX_URL)' -o mnt/bin/toybox; \
		hash=$$(sha256sum mnt/bin/toybox); \
		[[ $${hash%% *} == '$(TOYBOX_SHA256)' ]] || { echo 'Toybox checksum mismatch.' >&2; exit 1; }; \
		chmod +x mnt/bin/toybox; \
	fi
	@if [[ $$(LC_ALL=C readelf -lW mnt/bin/toybox) == *'Requesting program interpreter:'* ]]; then \
		echo 'Toybox must be statically linked.' >&2; exit 1; \
	fi
	mnt/bin/toybox sh -c 'exit 0'
	ln -sfn toybox mnt/bin/sh
	@install_elf() { \
		local src="$$1" dst="$$2" libdir="$$3" interp deps name arrow resolved lib; \
		if [[ ! -f "$$src" || ! -x "$$src" ]]; then printf 'Executable missing: %s\n' "$$src" >&2; exit 1; fi; \
		interp=$$(LC_ALL=C readelf -lW "$$src" | sed -n 's/.*Requesting program interpreter: \(.*\)]/\1/p'); \
		case "$$interp" in \
			'') LC_ALL=C ldd "$$src" 2>&1 || true ;; \
			*/ld-musl-*.so.1) deps=$$(LC_ALL=C "$$interp" --list "$$src") ;; \
			*) deps=$$(LC_ALL=C ldd "$$src") ;; \
		esac; \
		stage=$$(mktemp "mnt$$dst.XXXXXX"); \
		trap 'unlink "$$stage"' EXIT; \
		cp -Lv --preserve=mode "$$src" "$$stage"; \
		chmod a-s "$$stage"; \
		if [[ -n "$$interp" ]]; then \
			mkdir -p "mnt$$libdir"; \
			printf '%s\n' "$$deps"; \
			if grep -Eq '=>[[:space:]]+not found' <<< "$$deps"; then exit 1; fi; \
			while read -r name arrow resolved; do \
				lib="mnt$$libdir/$$name"; \
				cp -Lv --remove-destination "$${resolved% (*}" "$$lib"; \
				if [[ -n $$(patchelf --print-rpath "$$lib") ]]; then \
					chmod u+w "$$lib"; \
					patchelf --set-rpath "$$libdir" "$$lib"; \
				fi; \
			done < <(grep -E '^[[:space:]]*[^/[:space:]][^[:space:]]*[[:space:]]+=>[[:space:]]+/' <<< "$$deps"); \
			cp -Lv --remove-destination "$$interp" "mnt$$libdir/$${interp##*/}"; \
			chmod u+w "$$stage"; \
			patchelf --set-interpreter "$$libdir/$${interp##*/}" --force-rpath --set-rpath "$$libdir" "$$stage"; \
		fi; \
		mv -fT "$$stage" "mnt$$dst"; \
		trap - EXIT; \
	}; \
	install_elf "$(CODEX)" /bin/codex /lib; \
	bwrap="$(BWRAP)"; \
	if [[ -z "$$bwrap" ]]; then \
		bundled="$$(dirname "$$(readlink -f "$(CODEX)")")/codex-resources/bwrap"; \
		if [[ -x "$$bundled" ]]; then bwrap="$$bundled"; else bwrap=$$(command -v bwrap || true); fi; \
	fi; \
	if [[ -n "$$bwrap" ]]; then \
		mkdir -p mnt/bin/codex-resources; \
		install_elf "$$bwrap" /bin/codex-resources/bwrap /lib/bwrap; \
	fi
	cp -Lv --remove-destination /etc/{resolv.conf,hosts} mnt/etc/
	cp -Lv --remove-destination "$(CA_CERTS)" mnt/etc/ca-certificates.crt
	@auth="$${CODEX_HOME:-$$HOME/.codex}/auth.json"; \
	install -d -m 700 mnt/home/.codex; \
	if [[ -f "$$auth" && "$$auth" -nt mnt/home/.codex/auth.json ]]; then \
		install -m 600 "$$auth" mnt/home/.codex/auth.json; \
	fi

# Switch the namespace root so Bubblewrap can create its own user namespace.
chroot: all
	mkdir -pv mnt/{dev,proc}
	@for device in null:3 zero:5 full:7 random:8 urandom:9; do \
		path="mnt/dev/$${device%:*}"; \
		[[ -c "$$path" ]] || $(SUDO) mknod -m 666 "$$path" c 1 "$${device#*:}"; \
	done
	[[ -c mnt/dev/tty ]] || $(SUDO) mknod -m 666 mnt/dev/tty c 5 0
	@printf 'ix:x:%s:%s::/home:/bin/sh\n' "$$(id -u)" "$$(id -g)" > mnt/etc/passwd
	@printf 'ix:x:%s:\n' "$$(id -g)" > mnt/etc/group
	$(SUDO) $(if $(SUDO),--preserve-env=$(AUTH_ENV)) unshare --mount --pid --fork -- sh -eu -c '\
		mount --bind mnt mnt; \
		mount -t proc proc mnt/proc; \
		cd mnt; \
		pivot_root . .; \
		cd /; \
		/bin/toybox umount -l .; \
		exec /bin/toybox su -p -s /bin/toybox ix env HOME=/home CODEX_HOME=/home/.codex \
			PATH=/bin:/bin/codex-resources SHELL=/bin/sh SSL_CERT_FILE=/etc/ca-certificates.crt "$$@"' sh $(CHROOT_COMMAND)
