# SPDX-License-Identifier: GPL-2.0-only
#
# Image rules for the NETGEAR (Foxconn) boards on the xRX500 SoCs.
#
# Same EVA-era SoC, different boot loader: these boards run a DNI
# U-Boot which boots a plain uImage with bootm, with no preamble or
# EVA packing.
#
# The load address is not the EVA one. This U-Boot's bootm memmoves
# the image from its staging buffer to the load address through the
# cache and jumps without flushing, so a kernel loaded at a cached
# address starts from stale memory and resets at the jump. Vendor
# images load at an uncached address for the same reason. Enter in
# KSEG1; the lzma-loader flushes the caches before anything runs
# cached.
# Per-device: all image .mk files are read before any device is
# evaluated, so a file-scope assignment here would override the AVM
# boards' load address too.

define Device/netgear_d7000-v2
  KERNEL_LOADADDR := 0xa3000000
  KERNEL_ENTRY := 0xa3000000
  KERNEL := kernel-bin | append-dtb | lzma | loader-kernel | uImage none
  KERNEL_INITRAMFS := $$(KERNEL)
  DEVICE_VENDOR := NETGEAR
  DEVICE_MODEL := D7000
  DEVICE_VARIANT := v2
  SOC := xrx500
  DEVICE_DTS := netgear_d7000v2
  # The factory image is a NETGEAR .chk (make_chk.py around a
  # mkimage -T multi fullimage) installed through the vendor web UI;
  # it is not wired into the build yet. sysupgrade works from a
  # running OpenWrt: it rewrites the active bank's kernel/rootfs UBI
  # volumes in place.
  DEFAULT := n
  IMAGES := sysupgrade.bin
  IMAGE/sysupgrade.bin := sysupgrade-tar | append-metadata
  DEVICE_PACKAGES := kmod-dsa-lantiq-gswip-xrx500 xrx500-phy11g-firmware \
	uboot-envtools kmod-vrx320-ep kmod-vrx320-tc-ptm kmod-ltq-vdsl-vr10 \
	kmod-ltq-vdsl-vr10-mei ltq-vdsl-vr10-app dsl-vr10-firmware-xdsl
endef
TARGET_DEVICES += netgear_d7000-v2
