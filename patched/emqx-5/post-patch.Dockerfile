ARG BASE=scratch
FROM ${BASE}
USER 0
RUN mkdir -p /var/lib/apt/lists/partial \
 && apt-get update \
 && apt-get install --no-install-recommends -y curl \
 && rm -rf /var/lib/apt/lists/*
# The 5.10.4 base lags trixie-security: openssl/libssl3t64 3.5.9-1~deb13u1 are
# reported, and 3.5.10-1~deb13u1 carries the fix.
RUN apt-get update \
 && apt-get install --only-upgrade --no-install-recommends -y openssl libssl3t64 openssl-provider-legacy \
 && dpkg --compare-versions "$(dpkg-query -W -f='${Version}' openssl)" ge 3.5.10-1~deb13u1 \
 && rm -rf /var/lib/apt/lists/*
USER emqx
