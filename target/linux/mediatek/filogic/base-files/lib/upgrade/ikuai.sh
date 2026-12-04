#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later

ikuai_q3000_read_environment() {
	local config=$1 output=$2
	fw_printenv -c "$config" > "$output" 2> "$output.errors" &&
		[ ! -s "$output.errors" ]
}

ikuai_q3000_prepare_environment() {
	local work="$1" expected_parts="$2" expanded_parts="$3"
	local preview=$work/env.preview config=$work/preview.config parts

	dd if="$work/env.snapshot" of="$preview" bs=131072 count=1 2>/dev/null || return 1
	printf '%s 0x0 0x20000\n' "$preview" > "$config" || return 1

	if [ "$(tr -d '\377' < "$work/env.snapshot" | wc -c)" -eq 0 ]; then
		[ -n "$expected_parts" ] || return 0
		# Populate the stock U-Boot defaults instead of fw_setenv's defaults.
		fw_printenv -c "$config" > "$work/env.fallback" 2>/dev/null || return 1
		awk -F= '/^[A-Za-z0-9_]+=/ { print $1 }' "$work/env.fallback" > "$work/env.batch" || return 1
		cat > "$work/env.before" <<-'EOF' || return 1
			bootdelay=2
			baudrate=115200
			ipaddr=192.168.1.1
			serverip=192.168.1.2
			netmask=255.255.255.0
			loadaddr=0x46000000
			arch=arm
			cpu=armv8
			board=mt7981
			board_name=mt7981
			vendor=mediatek
			soc=mediatek
			env_fdt_path=/config/environment
		EOF
		sed 's/=/ /' "$work/env.before" >> "$work/env.batch" || return 1
	else
		ikuai_q3000_read_environment "$config" "$work/env.before" || return 1
		parts=$(sed -n '/^mtdparts=/p' "$work/env.before")
		case "$parts" in
			''|"mtdparts=$expanded_parts") ;;
			*) return 1 ;;
		esac
		[ "$parts" != "$expected_parts" ] || return 0
	fi

	if [ -n "$expected_parts" ]; then
		printf 'mtdparts %s\n' "$expanded_parts" >> "$work/env.batch" || return 1
	else
		printf 'mtdparts\n' > "$work/env.batch" || return 1
	fi
	fw_setenv -c "$config" -s "$work/env.batch" &&
		ikuai_q3000_read_environment "$config" "$work/env.after" &&
		[ "$(sed -n '/^mtdparts=/p' "$work/env.after")" = "$expected_parts" ] || return 1
	sed '/^mtdparts=/d' "$work/env.before" | sort > "$work/env.expected" || return 1
	sed '/^mtdparts=/d' "$work/env.after" | sort > "$work/env.observed" || return 1
	cmp -s "$work/env.expected" "$work/env.observed"
}

ikuai_q3000_verify_partition() {
	local partition="/sys/class/mtd/mtd$1"
	[ "$(cat "$partition/name")" = "$2" ] &&
	[ "$(cat "$partition/offset")" -eq "$3" ] &&
	[ "$(cat "$partition/size")" -eq "$4" ] &&
	[ "$(cat "$partition/flags")" = 0x400 ]
}

ikuai_q3000_fail() {
	echo "IK-Q3000: $*" >&2
	return 1
}

ikuai_q3000_check_recovery() {
	local target_size

	case "$1" in
	ikuai,q3000-rescue)
		target_size=117440512
		;;
	ikuai,q3000-restore)
		target_size=67108864
		;;
	*)
		return 1
		;;
	esac

	awk '$2 == "/" && ($3 == "rootfs" || $3 == "ramfs" || $3 == "tmpfs") { ram = 1 } END { exit !ram }' /proc/mounts ||
		{ ikuai_q3000_fail "boot the recovery initramfs before switching layouts"; return 1; }
	ikuai_q3000_verify_partition 1 Config 1048576 524288 &&
		ikuai_q3000_verify_partition 4 ubi-install 5767168 "$target_size" &&
		[ "$(cat /sys/class/mtd/mtd4/erasesize)" -eq 131072 ] &&
		[ "$(cat /sys/class/mtd/mtd4/writesize)" -eq 2048 ] &&
		[ "$(cat /sys/class/mtd/mtd4/bad_blocks)" -eq 0 ] &&
		[ "$(cat /sys/class/mtd/mtd4/ecc_failures)" -eq 0 ] &&
		[ "$(ls -1 /sys/class/ubi)" = version ] ||
		{ ikuai_q3000_fail "installation partition is not ready"; return 1; }
	printf '%s  %s\n' c4c03d1b5054d14ff3d7795ffc310e8db52c5577ae5333eb53b2a3f7d550df7c /dev/mtd3ro |
		sha256sum -c - >/dev/null || ikuai_q3000_fail "unsupported stock U-Boot"
}

ikuai_q3000_prepare_upgrade() {
	local image="$1" work=/tmp/q3000-upgrade
	local board target_board expected_parts= board_dir contents
	local expanded_parts='nmbm0:1024k(bl2),512k(u-boot-env),2048k(factory),2048k(fip),114688k(ubi)'

	board="$(board_name)"
	ikuai_q3000_check_recovery "$board" || return 1
	case "$board" in
	ikuai,q3000-rescue)
		target_board=ikuai_q3000-112m
		expected_parts="mtdparts=$expanded_parts"
		;;
	ikuai,q3000-restore)
		target_board=ikuai_q3000
		;;
	esac

	# Keep the checked inputs in /tmp, which is carried into sysupgrade's ramfs.
	(umask 077; mkdir "$work") || return 1
	sha256sum /dev/mtd0ro /dev/mtd1ro /dev/mtd2ro /dev/mtd3ro > "$work/protected.sha256" || return 1
	cat /dev/mtd1ro > "$work/env.snapshot" &&
		[ "$(wc -c < "$work/env.snapshot")" -eq 524288 ] &&
		ikuai_q3000_prepare_environment "$work" "$expected_parts" "$expanded_parts" ||
		{ ikuai_q3000_fail "unsupported or invalid U-Boot environment"; return 1; }

	board_dir="sysupgrade-$target_board"
	contents="$(tar -tf "$image")" &&
		[ "$(printf '%s\n' "$contents" | sed -n '/^sysupgrade-[^/]*\/$/p')" = "$board_dir/" ] &&
		nand_do_platform_check "$target_board" "$image" &&
		tar -xf "$image" -C "$work" "$board_dir/kernel" "$board_dir/root" &&
		[ -s "$work/$board_dir/kernel" ] && [ -s "$work/$board_dir/root" ] ||
		{ ikuai_q3000_fail "invalid upgrade image for this recovery layout"; return 1; }

	printf '%s\n' "$board_dir" > "$work/board-dir" &&
		cat /sys/class/mtd/mtd4/size > "$work/target-size"
}

ikuai_q3000_verify_volume() {
	local ubi="$1" name="$2" expected="$3" volume actual
	volume="$(nand_find_volume "$ubi" "$name")"
	[ -n "$volume" ] || return 1
	actual="$(head -c "$(wc -c < "$expected")" "/dev/$volume" | sha256sum)"
	expected="$(sha256sum "$expected")"
	[ "${actual%% *}" = "${expected%% *}" ]
}

ikuai_q3000_do_upgrade() {
	local image="$1" work=/tmp/q3000-upgrade
	local target_size board_dir ubi
	target_size="$(cat "$work/target-size")" &&
		board_dir="$(cat "$work/board-dir")" &&
		sha256sum -c "$work/protected.sha256" || return 1

	# The current layout can leave valid UBI headers beyond its other boundary.
	# Reinitialize the entire target before the standard NAND upgrade writes it.
	CI_UBIPART=ubi-install
	ubiformat /dev/mtd4 -y -q -s 2048 -O 2048 &&
		nand_do_flash_file "$image" || return 1
	ubi="$(nand_find_ubi "$CI_UBIPART")"
	[ -n "$ubi" ] &&
		[ "$(cat "/sys/class/ubi/$ubi/total_eraseblocks")" -eq "$((target_size / 131072))" ] &&
		[ "$(cat "/sys/class/ubi/$ubi/bad_peb_count")" -eq 0 ] &&
		[ "$(cat /sys/class/mtd/mtd4/ecc_failures)" -eq 0 ] &&
		ikuai_q3000_verify_volume "$ubi" kernel "$work/$board_dir/kernel" &&
		ikuai_q3000_verify_volume "$ubi" rootfs "$work/$board_dir/root" &&
		sha256sum -c "$work/protected.sha256" ||
		{ ikuai_q3000_fail "installed image readback mismatch"; return 1; }

	# Change the layout seen by stock U-Boot only after verifying the new system.
	[ -f "$work/env.batch" ] || return 0
	printf '%s\n' '/dev/mtd1 0x0 0x20000 0x20000' > "$work/fw_env.config" &&
		fw_setenv -c "$work/fw_env.config" -s "$work/env.batch" &&
		{
			cat "$work/env.preview"
			dd if="$work/env.snapshot" bs=131072 skip=1 2>/dev/null
		} > "$work/env.expected.bin" &&
		cmp -s "$work/env.expected.bin" /dev/mtd1ro ||
		{ ikuai_q3000_fail "U-Boot environment readback mismatch"; return 1; }
}
