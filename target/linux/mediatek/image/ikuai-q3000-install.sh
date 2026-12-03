#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later

read_environment() {
	local config=$1 output=$2
	fw_printenv -c "$config" > "$output" 2> "$output.errors" &&
		[ ! -s "$output.errors" ]
}

prepare_environment() {
	local preview=$work/env.preview config=$work/preview.config parts

	dd if="$work/env.snapshot" of="$preview" bs=131072 count=1 2>/dev/null || return 1
	printf '%s 0x0 0x20000\n' "$preview" > "$config" || return 1

	if [ "$(tr -d '\377' < "$work/env.snapshot" | wc -c)" -eq 0 ]; then
		source_name=ubi-source-stock
		source_size=67108864
		[ "$layout" = expanded ] || return 0
		# Populate the stock U-Boot defaults instead of fw_setenv's defaults.
		fw_printenv -c "$config" > "$work/env.fallback" 2>/dev/null || return 1
		awk -F= '/^[A-Za-z0-9_]+=/ { print $1 }' "$work/env.fallback" > "$env_batch" || return 1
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
		sed 's/=/ /' "$work/env.before" >> "$env_batch" || return 1
	else
		read_environment "$config" "$work/env.before" || return 1
		parts=$(sed -n '/^mtdparts=/p' "$work/env.before")
		case "$parts" in
			'')
				source_name=ubi-source-stock
				source_size=67108864
				;;
			"mtdparts=$expanded_parts")
				source_name=ubi-source-expanded
				source_size=117440512
				;;
			"mtdparts=$legacy_parts")
				source_name=ubi-source-legacy
				source_size=120061952
				;;
			*) return 1 ;;
		esac
		[ "$parts" != "$expected_parts" ] || return 0
	fi

	if [ "$layout" = expanded ]; then
		printf 'mtdparts %s\n' "$expanded_parts" >> "$env_batch" || return 1
	else
		printf 'mtdparts\n' > "$env_batch" || return 1
	fi
	fw_setenv -c "$config" -s "$env_batch" &&
		read_environment "$config" "$work/env.after" &&
		[ "$(sed -n '/^mtdparts=/p' "$work/env.after")" = "$expected_parts" ] || return 1
	sed '/^mtdparts=/d' "$work/env.before" | sort > "$work/env.expected" || return 1
	sed '/^mtdparts=/d' "$work/env.after" | sort > "$work/env.observed" || return 1
	cmp -s "$work/env.expected" "$work/env.observed"
}

install_q3000() (
	work=/tmp/install
	image=$work/factory.ubi
	attached=
	parts_prefix='nmbm0:1024k(bl2),512k(u-boot-env),2048k(factory),2048k(fip),'
	expanded_parts="${parts_prefix}114688k(ubi)"
	legacy_parts="${parts_prefix}117248k(ubi)"
	config=$work/fw_env.config
	env_batch=$work/env.batch
	protected=$work/protected.sha256

	step() {
		printf '%s\n' "$*"
	}

	fail() {
		[ -z "$attached" ] || ubidetach -m "$attached" || true
		step "Failed: $*"
		exit 1
	}

	verify_partition() {
		local partition="/sys/class/mtd/mtd$1"
		[ "$(cat "$partition/name")" = "$2" ] &&
		[ "$(cat "$partition/offset")" -eq "$3" ] &&
		[ "$(cat "$partition/size")" -eq "$4" ] &&
		[ "$(cat "$partition/flags")" = 0x400 ]
	}

	verify_volume() {
		local device value
		device=$(volume_device "$1") || return 1
		value=$(head -c "$2" "$device" | sha256sum)
		[ "${value%% *}" = "$3" ]
	}

	volume_device() {
		local volume
		for volume in /sys/class/ubi/ubi0_*; do
			[ -f "$volume/name" ] && [ "$(cat "$volume/name")" = "$1" ] || continue
			make_device "$volume" || return 1
			printf '/dev/%s\n' "${volume##*/}"
			return 0
		done
		return 1
	}

	step 'Checking device and image'
	. /q3000-image-sizes || fail 'Cannot read image manifest'
	case "$layout" in
		stock)
			compatible=ikuai,q3000-restore
			target_size=67108864
			expected_parts=
			;;
		expanded)
			compatible=ikuai,q3000-rescue
			target_size=117440512
			expected_parts="mtdparts=$expanded_parts"
			;;
		*) fail 'Unsupported installation layout' ;;
	esac
	[ "$(tr '\000' '\n' < /sys/firmware/devicetree/base/compatible | head -n 1)" = "$compatible" ] &&
		awk '$2 == "/" && ($3 == "rootfs" || $3 == "tmpfs" || $3 == "ramfs") { ram = 1 } END { exit !ram }' /proc/mounts || fail 'This image requires the Q3000 RAM installer'
	verify_partition 1 Config 1048576 524288 || fail 'Unexpected U-Boot environment partition'
	verify_partition 4 ubi-install 5767168 "$target_size" || fail 'Unexpected installation partition'
	[ "$(cat /sys/class/mtd/mtd4/erasesize)" -eq 131072 ] &&
		[ "$(cat /sys/class/mtd/mtd4/writesize)" -eq 2048 ] &&
		[ "$(cat /sys/class/mtd/mtd4/bad_blocks)" -eq 0 ] &&
		[ "$(cat /sys/class/mtd/mtd4/ecc_failures)" -eq 0 ] &&
		[ "$(ls -1 /sys/class/ubi)" = version ] || fail 'Installation partition is not ready'
	printf '%s  %s\n' c4c03d1b5054d14ff3d7795ffc310e8db52c5577ae5333eb53b2a3f7d550df7c /dev/mtd3ro |
		sha256sum -c - || fail 'Unsupported stock U-Boot'
	sha256sum /dev/mtd0ro /dev/mtd2ro /dev/mtd3ro > "$protected" || fail 'Cannot read the protected partitions'
	printf '%s\n' '/dev/mtd1 0x0 0x20000 0x20000' > "$config" || fail 'Cannot prepare U-Boot environment configuration'
	cat /dev/mtd1ro > "$work/env.snapshot" || fail 'Cannot read U-Boot environment'
	[ "$(wc -c < "$work/env.snapshot")" -eq 524288 ] || fail 'Incomplete U-Boot environment read'
	env_hash=$(sha256sum "$work/env.snapshot") || fail 'Cannot checksum U-Boot environment'
	env_hash=${env_hash%% *}
	prepare_environment || fail 'Unsupported or invalid U-Boot environment'
	{
		cat "$work/env.preview"
		dd if="$work/env.snapshot" bs=131072 skip=1 2>/dev/null
	} > "$work/env.expected.bin" || fail 'Cannot prepare U-Boot environment readback'
	[ "$(wc -c < "$work/env.expected.bin")" -eq 524288 ] || fail 'Incomplete U-Boot environment preview'

	step 'Reading the staged firmware from the read-only UBI partition'
	source_device=$(awk -v name="\"$source_name\"" '$4 == name { print substr($1, 4, length($1) - 4) }' /proc/mtd)
	[ -n "$source_device" ] &&
		[ "$(cat "/sys/class/mtd/mtd$source_device/offset")" -eq 5767168 ] &&
		[ "$(cat "/sys/class/mtd/mtd$source_device/size")" -eq "$source_size" ] &&
		[ "$(cat "/sys/class/mtd/mtd$source_device/flags")" = 0x0 ] || fail 'Unexpected read-only source partition'
	ubiattach -m "$source_device" -d 0 -O 2048 || fail 'Cannot attach the staged UBI'
	attached=$source_device
	[ "$(cat /sys/class/ubi/ubi0/mtd_num)" -eq "$source_device" ] &&
		[ "$(cat /sys/class/ubi/ubi0/ro_mode)" -eq 1 ] || fail 'Staged UBI is not read-only'
	kernel_volume=$(volume_device kernel) && root_volume=$(volume_device rootfs) || fail 'Staged volumes are missing'
	{
		cat /q3000-kernel-prefix
		tail -c "+$source_offset" "$kernel_volume" | head -c "$shared_kernel_size"
		cat /q3000-kernel-suffix
	} > "$work/kernel" || fail 'Cannot reconstruct the production FIT'
	head -c "$rootfs_size" "$root_volume" > "$work/rootfs" || fail 'Cannot read the staged SquashFS'
	printf '%s  %s\n' "$kernel_sha256" "$work/kernel" \
		"$rootfs_sha256" "$work/rootfs" | sha256sum -c - || fail 'Staged payload checksum mismatch'
	ubidetach -m "$source_device" || fail 'Cannot detach the staged UBI'
	attached=
	cat > "$work/ubinize.cfg" <<-EOF
		[kernel]
		mode=ubi
		vol_id=0
		vol_type=dynamic
		vol_name=kernel
		image=$work/kernel
		[rootfs]
		mode=ubi
		vol_id=1
		vol_type=dynamic
		vol_name=rootfs
		image=$work/rootfs
		[rootfs_data]
		mode=ubi
		vol_id=2
		vol_type=dynamic
		vol_name=rootfs_data
		vol_size=1MiB
		vol_flags=autoresize
	EOF
	ubinize -o "$image" -p 128KiB -m 2048 -s 2048 -O 2048 -Q "$ubi_sequence" "$work/ubinize.cfg" || fail 'Cannot build the production UBI image'
	# ubiformat initializes the remaining PEBs, including the five empty blocks
	# emitted by the host build's patched ubinize.
	[ "$(wc -c < "$image")" -eq "$ubi_image_size" ] || fail 'Unexpected production UBI size'

	step 'Writing the installation partition'
	printf '%s  %s\n' "$env_hash" /dev/mtd1ro | sha256sum -c - || fail 'The environment changed during installation'
	ubiformat /dev/mtd4 -y -q -s 2048 -O 2048 -Q "$ubi_sequence" -f "$image" || fail 'ubiformat failed'

	step 'Verifying installed firmware volumes'
	ubiattach -m 4 -d 0 -O 2048 || fail 'Cannot attach the new UBI'
	attached=4
	[ "$(cat /sys/class/ubi/ubi0/mtd_num)" -eq 4 ] &&
		[ "$(cat /sys/class/ubi/ubi0/ro_mode)" -eq 0 ] &&
		[ "$(cat /sys/class/ubi/ubi0/total_eraseblocks)" -eq "$((target_size / 131072))" ] &&
		[ "$(cat /sys/class/ubi/ubi0/bad_peb_count)" -eq 0 ] &&
		[ "$(cat /sys/class/mtd/mtd4/ecc_failures)" -eq 0 ] || fail 'Unexpected UBI geometry or health'
	verify_volume kernel "$kernel_size" "$kernel_sha256" || fail 'Kernel readback mismatch'
	verify_volume rootfs "$rootfs_size" "$rootfs_sha256" || fail 'Root filesystem readback mismatch'
	ubidetach -m 4 || fail 'Cannot detach the verified UBI'
	attached=
	sha256sum -c "$protected" || fail 'A protected partition changed'

	step 'Setting the U-Boot partition boundary'
	printf '%s  %s\n' "$env_hash" /dev/mtd1ro | sha256sum -c - || fail 'The environment changed during installation'
	if [ -f "$env_batch" ]; then
		fw_setenv -c "$config" -s "$env_batch" || fail 'Cannot save the U-Boot partition boundary'
	fi
	cmp -s "$work/env.expected.bin" /dev/mtd1ro || fail 'U-Boot environment readback mismatch'
	sync || fail 'Could not flush installation writes'
	step 'Installation verified. Rebooting into OpenWrt'
)

make_device() {
	local path=$1 numbers name
	numbers=$(cat "$path/dev") || return 1
	name=${path##*/}
	rm -f "/dev/$name" &&
		mknod "/dev/$name" c "${numbers%:*}" "${numbers#*:}"
}

setup() {
	mount -t proc proc /proc &&
		mount -t sysfs sysfs /sys &&
		mount -t tmpfs tmpfs /tmp || return 1
	local device
	for device in /sys/class/mtd/mtd* /sys/class/misc/ubi_ctrl; do
		[ ! -f "$device/dev" ] || make_device "$device" || return 1
	done
	[ -c /dev/ubi_ctrl ] && /bin/busybox mkdir /tmp/install
}

export PATH=/bin:/usr/sbin
export LC_ALL=C
if setup && install_q3000; then
	reboot -f
fi
printf '%s\n' 'Q3000 installation stopped. Use the stock U-Boot recovery page to retry.'
while :; do sleep 3600; done
