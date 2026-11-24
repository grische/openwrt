# SPDX-License-Identifier: GPL-2.0-only

# Print the base MAC address from the AMIT P-section in an MTD partition.
# /usr/libexec/amit-psection-mac describes the format. It prints the reason
# to stderr if it finds no valid address.
mtd_get_mac_amit_psection() {
	local mtdname="$1"
	local part

	part=$(find_mtd_part "$mtdname")
	if [ -z "$part" ]; then
		echo "mtd_get_mac_amit_psection: partition $mtdname not found!" >&2
		return 1
	fi

	/usr/libexec/amit-psection-mac "$part"
}
