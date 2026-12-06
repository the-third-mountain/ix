SHELL := $(shell command -v bash)
.SHELLFLAGS := -eu -o pipefail -c

CODEX ?= $(shell command -v codex)
TOYBOX ?=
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
	# Keep the loader that matches Codex's libc ABI.
	@src="$(CODEX)"; \
	if [[ ! -f "$$src" || ! -x "$$src" ]]; then echo 'Set CODEX to the Codex executable.' >&2; exit 1; fi; \
	interp=$$(LC_ALL=C readelf -lW "$$src" | sed -n 's/.*Requesting program interpreter: \(.*\)]/\1/p'); \
	case "$$interp" in \
		'') LC_ALL=C ldd "$$src" 2>&1 || true ;; \
		*/ld-musl-*.so.1) deps=$$(LC_ALL=C "$$interp" --list "$$src") ;; \
		*) deps=$$(LC_ALL=C ldd "$$src") ;; \
	esac; \
	stage=$$(mktemp mnt/bin/.codex.XXXXXX); \
	trap 'unlink "$$stage"' EXIT; \
	cp -Lv --preserve=mode "$$src" "$$stage"; \
	if [[ -n "$$interp" ]]; then \
		printf '%s\n' "$$deps"; \
		if grep -Eq '=>[[:space:]]+not found' <<< "$$deps"; then exit 1; fi; \
		while read -r name arrow resolved; do \
			path="$${resolved% (*}"; \
			lib="mnt/lib/$$name"; \
			cp -Lv --remove-destination "$$path" "$$lib"; \
			if [[ -n $$(patchelf --print-rpath "$$lib") ]]; then \
				chmod u+w "$$lib"; \
				patchelf --set-rpath /lib "$$lib"; \
			fi; \
		done < <(grep -E '^[[:space:]]*[^/[:space:]][^[:space:]]*[[:space:]]+=>[[:space:]]+/' <<< "$$deps"); \
		cp -Lv --remove-destination "$$interp" "mnt/lib/$${interp##*/}"; \
		chmod u+w "$$stage"; \
		patchelf --set-interpreter "/lib/$${interp##*/}" --force-rpath --set-rpath /lib "$$stage"; \
	fi; \
	mv -fT "$$stage" mnt/bin/codex; \
	trap - EXIT
	cp -Lv --remove-destination /etc/{resolv.conf,hosts} mnt/etc/
	cp -Lv --remove-destination "$(CA_CERTS)" mnt/etc/ca-certificates.crt
	@auth="$${CODEX_HOME:-$$HOME/.codex}/auth.json"; \
	install -d -m 700 mnt/home/.codex; \
	if [[ -f "$$auth" && "$$auth" -nt mnt/home/.codex/auth.json ]]; then \
		install -m 600 "$$auth" mnt/home/.codex/auth.json; \
	fi

# Codex resolves its own executable through /proc/self/exe.
chroot: all
	mkdir -pv mnt/{dev,proc}
	[[ -c mnt/dev/null ]] || $(SUDO) mknod -m 666 mnt/dev/null c 1 3
	[[ -c mnt/dev/tty ]] || $(SUDO) mknod -m 666 mnt/dev/tty c 5 0
	$(SUDO) $(if $(SUDO),--preserve-env=$(AUTH_ENV)) unshare --mount --pid --fork --mount-proc="$$PWD/mnt/proc" -- \
		chroot --userspec="+$$(id -u):+$$(id -g)" mnt \
		/bin/toybox env HOME=/home CODEX_HOME=/home/.codex PATH=/bin SHELL=/bin/sh \
		SSL_CERT_FILE=/etc/ca-certificates.crt $(CHROOT_COMMAND)
