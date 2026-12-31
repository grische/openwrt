# SPDX-License-Identifier: GPL-2.0-only
#
# xRX200 (VR9) devices. Recipes carried over from target/linux/lantiq
# (image/Makefile, tp-link_legacy.mk, vr9.mk) for the boards on the
# modernized stack.

KERNEL_LOADADDR := 0x80002000
KERNEL_ENTRY := 0x80002000

DEVICE_VARS += TPLINK_FLASHLAYOUT TPLINK_HWID TPLINK_HWREV TPLINK_HWREVADD TPLINK_HVERSION

define Device/dsa-migration
  DEVICE_COMPAT_VERSION := 1.1
  DEVICE_COMPAT_MESSAGE := Config cannot be migrated from swconfig to DSA
endef

define Device/lantiqTpLink
  DEVICE_VENDOR := TP-Link
  TPLINK_HWREVADD := 0
  TPLINK_HVERSION := 2
  KERNEL := kernel-bin | append-dtb | lzma
  KERNEL_INITRAMFS := kernel-bin | append-dtb | lzma | \
	tplink-v2-header -s -V "ver. 1.0"
  IMAGES := sysupgrade.bin
  IMAGE/sysupgrade.bin := tplink-v2-image -s -V "ver. 1.0" | \
	check-size | append-metadata
endef

# The VR9 on-SoC DSL stack; only for the VR9 boards, since the xRX330
# boards take the vr10/VRX320 PCIe stack and the two conflict file-wise.
VR9_DSL_PACKAGES := ltq-vdsl-vr9-vectoring-fw-installer kmod-ltq-vdsl-vr9-mei \
	kmod-ltq-vdsl-vr9 kmod-ltq-ptm-vr9 ltq-vdsl-vr9-app \
	dsl-vrx200-firmware-xdsl-a dsl-vrx200-firmware-xdsl-b-patch

define Device/tplink_tdw8970
  $(Device/dsa-migration)
  $(Device/lantiqTpLink)
  DEVICE_MODEL := TD-W8970
  DEVICE_VARIANT := v1
  TPLINK_FLASHLAYOUT := 8Mltq
  TPLINK_HWID := 0x89700001
  TPLINK_HWREV := 1
  IMAGE_SIZE := 7680k
  DEVICE_PACKAGES := kmod-ath9k wpad-basic-mbedtls kmod-usb-dwc2 \
	kmod-usb-ledtrig-usbport xrx200-rev1.1-phy11g-firmware \
	xrx200-rev1.2-phy11g-firmware $(VR9_DSL_PACKAGES)
  SUPPORTED_DEVICES += TDW8970
endef
TARGET_DEVICES += tplink_tdw8970

define Device/bt_homehub-v5a
  $(Device/dsa-migration)
  $(Device/NAND)
  DEVICE_VENDOR := British Telecom (BT)
  DEVICE_MODEL := Home Hub 5
  DEVICE_VARIANT := Type A
  BOARD_NAME := BTHOMEHUBV5A
  DEVICE_PACKAGES := kmod-ath9k kmod-owl-loader kmod-ath10k-ct \
	ath10k-firmware-qca988x-ct wpad-basic-mbedtls kmod-usb-dwc2 \
	xrx200-rev1.1-phy11g-firmware xrx200-rev1.2-phy11g-firmware \
	$(VR9_DSL_PACKAGES)
  SUPPORTED_DEVICES += BTHOMEHUBV5A
endef
TARGET_DEVICES += bt_homehub-v5a

define Device/draytek_vigor2860
  $(Device/dsa-migration)
  $(Device/NAND)
  DEVICE_VENDOR := DrayTek
  DEVICE_MODEL := Vigor 2860
  DEVICE_VARIANT := ac
  SOC := vr9
  KERNEL_SIZE := 4096k
  IMAGE_SIZE := 27392k
  UBINIZE_OPTS := -E 5
  DEVICE_PACKAGES := kmod-dsa-qca8k kmod-phy-qca83xx kmod-usb-dwc2 \
	kmod-usb-ledtrig-usbport kmod-ath10k ath10k-firmware-qca988x \
	kmod-rt2800-pci rt2800-pci-firmware wpad-basic-mbedtls \
	xrx200-rev1.2-phy11g-firmware $(VR9_DSL_PACKAGES)
endef
TARGET_DEVICES += draytek_vigor2860

define Device/draytek_vigor2862
  $(Device/dsa-migration)
  $(Device/NAND)
  DEVICE_VENDOR := DrayTek
  DEVICE_MODEL := Vigor 2862
  SOC := xrx330
  KERNEL_SIZE := 4096k
  IMAGE_SIZE := 27392k
  UBINIZE_OPTS := -E 5
  DEVICE_PACKAGES := kmod-usb-dwc2 kmod-usb-ledtrig-usbport
endef
TARGET_DEVICES += draytek_vigor2862
