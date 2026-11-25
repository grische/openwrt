# The container of the xRX500 AI fix. It is OpenWrt's tools image, in which
# the kernel patch check also runs, plus the LLVM tools that
# configure-target.sh needs. The agent and its commands run in it.
FROM ghcr.io/openwrt/tools:latest
RUN apt-get update && \
	DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends clang llvm && \
	rm -rf /var/lib/apt/lists/*
