#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later

"""Create the installation FIT for the iKuai recovery uploader."""

import argparse
import hashlib
import os
from pathlib import Path
import struct
import subprocess
import tempfile


TOOLS = (
    "bin/busybox", "lib/libc.so", "lib/libgcc_s.so.1",
    "usr/sbin/fw_printenv", "usr/sbin/ubiattach", "usr/sbin/ubidetach",
    "usr/sbin/ubiformat", "usr/sbin/ubinize",
)
APPLETS = (
    "awk", "cat", "cmp", "dd", "grep", "head", "ls", "mknod", "mount",
    "reboot", "rm", "sed", "sh", "sha256sum", "sleep", "sort", "sync",
    "tail", "tr", "wc",
)


def kernel_data(fit):
    """Locate OpenWrt's inline kernel payload in the FIT structure."""
    magic, size, offset, strings, _, _, _, _, _, length = struct.unpack_from(">10I", fit)
    if magic != 0xd00dfeed or size > len(fit) or offset + length > size:
        raise ValueError("invalid FIT header")
    end = offset + length
    path = []
    while offset < end:
        token, = struct.unpack_from(">I", fit, offset)
        offset += 4
        if token == 1:
            terminator = fit.index(b"\0", offset, end)
            path.append(fit[offset:terminator])
            offset = (terminator + 4) & ~3
        elif token == 2:
            path.pop()
        elif token == 3:
            size, name = struct.unpack_from(">II", fit, offset)
            offset += 8
            if offset + size > end:
                raise ValueError("invalid FIT property")
            if path == [b"", b"images", b"kernel-1"] and fit[strings + name:strings + name + 5] == b"data\0":
                return offset, fit[offset:offset + size]
            offset += (size + 3) & ~3
        elif token == 9:
            break
        elif token != 4:
            raise ValueError("invalid FIT structure")
    raise ValueError("expected an inline kernel in the OpenWrt FIT")


def make_initramfs(work, args, manifest):
    root = work / "root"
    subprocess.run(
        ["unsquashfs4", "-no-progress", "-processors", "1", "-d", str(root), args.rootfs, *TOOLS],
        check=True, stdout=subprocess.DEVNULL,
    )
    archive = [
        f"dir /{directory} 0755 0 0"
        for directory in ("bin", "dev", "lib", "proc", "sys", "tmp", "usr", "usr/sbin", "var", "var/lock")
    ]
    archive += [f"file /{name} {root / name} 0755 0 0" for name in TOOLS]
    archive += [f"slink /bin/{name} busybox 0777 0 0" for name in APPLETS]
    archive += [
        "slink /usr/sbin/fw_setenv fw_printenv 0777 0 0",
        "slink /lib/ld-musl-aarch64.so.1 libc.so 0777 0 0",
        "nod /dev/console 0600 0 0 c 5 1",
        "nod /dev/null 0666 0 0 c 1 3",
        f"file /init {args.init} 0755 0 0",
    ]
    for name, data in manifest.items():
        path = work / name
        path.write_bytes(data)
        archive.append(f"file /{name} {path} 0400 0 0")
    files = work / "initramfs.list"
    files.write_text("\n".join(archive) + "\n")
    with (work / "initramfs").open("wb") as output:
        subprocess.run([args.gen_init_cpio, "-t", args.epoch, str(files)], stdout=output, check=True)


def build(args):
    production = Path(args.kernel).read_bytes()
    offset, kernel = kernel_data(production)
    root = Path(args.rootfs).read_bytes()
    if len(root) < 96 or root[:4] != b"hsqs":
        raise ValueError("expected a SquashFS root filesystem")
    root_size, = struct.unpack_from("<Q", root, 40)
    if not 96 <= root_size <= len(root):
        raise ValueError("invalid SquashFS length")
    leb = 126976
    ubi_blocks = 2 + sum((size + leb - 1) // leb for size in (len(production), root_size))

    with tempfile.TemporaryDirectory(prefix="q3000-install-") as temporary:
        work = Path(temporary)
        payload = work / "kernel.lzma"
        payload.write_bytes(kernel)
        initramfs = work / "initramfs"
        initramfs.write_bytes(b"\0")
        its = work / "installer.its"
        sample = work / "sample.itb"
        env = {**os.environ, "SOURCE_DATE_EPOCH": args.epoch}
        subprocess.run(
            [args.mkits, "-A", "arm64", "-C", "lzma", "-a", args.loadaddr, "-e", args.loadaddr,
             "-c", "config-1", "-v", args.version, "-D", "ikuai_q3000", "-k", str(payload),
             "-d", args.dtb, "-i", str(initramfs), "-o", str(its)],
            check=True, env=env,
        )
        subprocess.run(["mkimage", "-f", str(its), str(sample)], check=True, env=env, stdout=subprocess.DEVNULL)
        carrier_offset, carrier_kernel = kernel_data(sample.read_bytes())
        if carrier_kernel != kernel:
            raise ValueError("installer kernel differs from the production kernel")
        fields = {
            "layout": args.layout,
            "source_offset": carrier_offset + 1,
            "shared_kernel_size": len(kernel),
            "kernel_size": len(production),
            "kernel_sha256": hashlib.sha256(production).hexdigest(),
            "rootfs_size": root_size,
            "rootfs_sha256": hashlib.sha256(root[:root_size]).hexdigest(),
            "ubi_image_size": ubi_blocks * 131072,
            "ubi_sequence": int.from_bytes(hashlib.sha256(production).digest()[:4], "big") or 1,
        }
        make_initramfs(work, args, {
            "q3000-kernel-prefix": production[:offset],
            "q3000-kernel-suffix": production[offset + len(kernel):],
            "q3000-image-sizes": "".join(f"{key}={value}\n" for key, value in fields.items()).encode(),
        })
        output = Path(args.output)
        try:
            subprocess.run(["mkimage", "-f", str(its), str(output)], check=True, env=env)
            if kernel_data(output.read_bytes()) != (carrier_offset, kernel):
                raise ValueError("kernel offset changed when inserting the installer ramdisk")
        except (OSError, ValueError, subprocess.CalledProcessError):
            output.unlink(missing_ok=True)
            raise


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for argument in ("kernel", "rootfs", "dtb", "init", "gen-init-cpio", "mkits", "epoch", "loadaddr", "version", "output"):
        parser.add_argument(f"--{argument}", required=True)
    parser.add_argument("--layout", choices=("stock", "expanded"), required=True)
    build(parser.parse_args())
