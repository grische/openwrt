# SPDX-License-Identifier: GPL-2.0-only
ARCH:=mips
SUBTARGET:=xrx200
BOARDNAME:=XRX200 (VR9)
FEATURES+=nand ramdisk
CPU_TYPE:=24kc

DEFAULT_PACKAGES+=kmod-leds-gpio kmod-gpio-button-hotplug kmod-dsa-lantiq-gswip

define Target/Description
	Lantiq xRX200 (VR9) family, on the modernized interrupt and PCIe stack
endef
