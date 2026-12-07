ARG BASE=scratch
FROM ${BASE}
USER 0
# The trixie base lags trixie-security: openssl/libssl3t64 3.5.7-1~deb13u3 are
# reported, and 3.5.10-1~deb13u1 carries the fix.
RUN apt-get update \
 && apt-get install --only-upgrade --no-install-recommends -y \
	openssl libssl3t64 openssl-provider-legacy \
 && for pkg in openssl libssl3t64 openssl-provider-legacy; do \
	have="$(dpkg-query -W -f='${Version}' "$pkg")"; \
	dpkg --compare-versions "$have" ge 3.5.10-1~deb13u1 || { \
		printf 'error: %s is %s, want at least 3.5.10-1~deb13u1\n' "$pkg" "$have" >&2; exit 1; \
	}; \
	done \
 && rm -rf /var/lib/apt/lists/*
