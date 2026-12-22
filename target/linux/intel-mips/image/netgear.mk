# SPDX-License-Identifier: GPL-2.0-only
#
# Image rules for the NETGEAR (Foxconn) boards on the xRX500 SoCs.
#
# Same EVA-era SoC, different boot loader: these boards run a DNI U-Boot
# which boots a plain uImage with bootm, so Device/Default's
# kernel-bin | append-dtb | lzma | uImage lzma chain is right as it
# stands and there is no preamble/EVA packing here.
#
# Same file-scope value as seale.mk and for the same reason: the EVA
# load address is an SoC property (see the comment there).
KERNEL_LOADADDR := 0x80500000
KERNEL_ENTRY := 0x80500000

define Device/netgear_d7000-v2
  DEVICE_VENDOR := NETGEAR
  DEVICE_MODEL := D7000
  DEVICE_VARIANT := v2
  SOC := xrx500
  DEVICE_DTS := netgear_d7000v2
  # Bring-up phase: the ramboot initramfs uImage is the deliverable.
  # The flashable image is a NETGEAR .chk (mkchkimg) into the system_sw
  # partition and is not wired up yet, so the default sysupgrade.bin is
  # not installable on this board.
  DEFAULT := n
  DEVICE_PACKAGES := kmod-dsa-lantiq-gswip-xrx500 xrx500-phy11g-firmware \
	kmod-vrx320-ep kmod-vrx320-tc-ptm kmod-ltq-vdsl-vr10 \
	ltq-vdsl-vr10-app dsl-vr10-firmware-xdsl
endef
TARGET_DEVICES += netgear_d7000-v2
