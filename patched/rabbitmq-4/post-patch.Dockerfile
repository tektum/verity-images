# RabbitMQ builds Erlang against a vendored /opt/openssl, so Copa cannot patch
# the binary. Build the immutable 3.5.10 release commit so the post-patch layer
# keeps the OpenSSL version that carries the security fixes.
ARG BASE=scratch

FROM ${BASE} AS openssl-builder
USER 0

ARG OPENSSL_COMMIT=938b2b47eb2a7c2d12fd0f23aa14b560249883ca
ARG OPENSSL_SHA256=d02b6e969838d102887af8f3956e2710472dae2a070b4d943f5c76d1885a5672

RUN set -eux; \
	apt-get update; \
	apt-get install --yes --no-install-recommends \
		build-essential \
		ca-certificates \
		curl \
		perl \
	; \
	curl -fL -o openssl.tar.gz \
		"https://github.com/openssl/openssl/archive/${OPENSSL_COMMIT}.tar.gz"; \
	echo "$OPENSSL_SHA256 *openssl.tar.gz" | sha256sum --check --strict -; \
	mkdir -p /usr/src/openssl; \
	tar --extract --file openssl.tar.gz --directory /usr/src/openssl --strip-components 1; \
	rm openssl.tar.gz; \
	cd /usr/src/openssl; \
	case "$(dpkg --print-architecture)" in \
		amd64) target=linux-x86_64 ;; \
		arm64) target=linux-aarch64 ;; \
		*) exit 1 ;; \
	esac; \
	./Configure \
		"$target" \
		enable-fips \
		--prefix=/opt/openssl \
		--openssldir=/opt/openssl/etc/ssl \
		--libdir=/opt/openssl/lib \
		-Wl,-rpath=/opt/openssl/lib \
	; \
	make -j "$(getconf _NPROCESSORS_ONLN)"; \
	make install_sw install_ssldirs install_fips; \
	rm -rf /opt/openssl/etc/ssl/certs /opt/openssl/etc/ssl/private; \
	ln -s /etc/ssl/certs /etc/ssl/private /opt/openssl/etc/ssl

FROM ${BASE}
COPY --from=openssl-builder /opt/openssl /opt/openssl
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
