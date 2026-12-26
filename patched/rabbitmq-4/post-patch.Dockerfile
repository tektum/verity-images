ARG BASE=scratch

FROM ${BASE}
# Copa follows the lagging Trivy report, so upgrade the packages the dashboard
# still reports here, and assert the versions that carry the fixes.
# - ca-certificates: drop the compromised eMudhra roots (emSign ECC Root CA - G3,
#   AAA Certificate Services).
# - util-linux: CVE-2026-76642, fixed in 2.39.3-9ubuntu6.7 (noble-security).
# - openssl: the 3.0.13-0ubuntu3.18 security update (noble-security).
RUN apt-get update \
 && apt-get install --only-upgrade --no-install-recommends -y \
	ca-certificates util-linux mount openssl libssl3t64 \
 && for spec in \
	ca-certificates:20260816ubuntu0.24.04.1 \
	util-linux:2.39.3-9ubuntu6.7 \
	mount:2.39.3-9ubuntu6.7 \
	openssl:3.0.13-0ubuntu3.18 \
	libssl3t64:3.0.13-0ubuntu3.18 \
	; do \
	pkg=${spec%%:*}; want=${spec#*:}; \
	have="$(dpkg-query -W -f='${Version}' "$pkg")"; \
	dpkg --compare-versions "$have" ge "$want" || { \
		printf 'error: %s is %s, want at least %s\n' "$pkg" "$have" "$want" >&2; exit 1; \
	}; \
	done \
 && rm -rf /var/lib/apt/lists/*
RUN openssl version \
 && erl -noshell -eval '[{<<"OpenSSL">>, _, Version}] = crypto:info_lib(), io:format("~s", [Version]).' -s init stop
