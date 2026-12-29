#!/bin/sh
# SPDX-License-Identifier: GPL-2.0+
#
# Runs the boot lines of a signed-boot U-Boot in the sandbox, with an emulated
# NAND and a FAT stick: what starts, and what is refused. The sandbox stops at
# the jump into the kernel.
#
# Every case also runs in a second build without CONFIG_BOOTM_SIGNED_OR_FLASH and
# CONFIG_FIT_REQUIRE_CONFIG_SIGS, against its own expectation, so a case that
# cannot fail shows up.
#
# Usage: test-signed-boot.sh [work directory]
# Needs what builds U-Boot, plus openssl, mkfs.vfat and mcopy. With mkfs.ubifs it also
# covers ubifsload.
set -eu

src=$(cd "$(dirname "$0")/../../.." && pwd)
work=${1:-$(mktemp -d)}
mkdir -p "$work/include/asm" "$work/img"
export NO_SDL=1

# The sandbox lacks this header, which UBIFS includes.
cat > "$work/include/asm/atomic.h" <<'END'
#define local_irq_save(flags) ((void)(flags = 0))
#define local_irq_restore(flags) ((void)(flags))
#include <asm-generic/atomic.h>
END

build() # <name> <the two options: -e or -d>
{
	out="$work/$1"
	mkdir -p "$out"
	{
		make -s -C "$src" O="$out" sandbox_defconfig
		# The options of the real build, less those the sandbox does not link without.
		grep -vE 'BOOTSTD|MMC' "$src/configs/nedap9g45_signed_boot.config" >> "$out/.config"
		"$src/scripts/config" --file "$out/.config" -e CMD_UBI -e CMD_UBI_RESIZE \
			-d EFI_LOADER -d TOOLS_MKEFICAPSULE -d UNIT_TEST -d UPL -d CMD_UPL \
			-d BOOTMETH_ANDROID -d ANDROID_BOOT_IMAGE "$2" BOOTM_SIGNED_OR_FLASH \
			"$2" FIT_REQUIRE_CONFIG_SIGS
		make -s -C "$src" O="$out" olddefconfig
		make -s -C "$src" O="$out" -j"$(nproc)" NO_SDL=1 \
			KCFLAGS="-I$work/include" u-boot tools
	} > "$out.log" 2>&1 || { tail -30 "$out.log"; exit 1; }
}
build on -e
build off -d
for option in BOOTM_SIGNED_OR_FLASH FIT_REQUIRE_CONFIG_SIGS; do
	grep -qx "CONFIG_$option=y" "$work/on/.config"
	grep -qx "# CONFIG_$option is not set" "$work/off/.config"
done
tools="$work/on/tools"
dtc="$work/on/scripts/dtc/dtc"

cd "$work/img"

# The control device tree: a NAND of 32 MiB, and the public key.
"$dtc" -q -O dtb -o u-boot.dtb - <<'END'
/dts-v1/;
/ {
	#address-cells = <1>;
	#size-cells = <1>;
	model = "signed boot test";
	reset { compatible = "sandbox,reset"; };
	binman { };
	nand-controller {
		#address-cells = <1>;
		#size-cells = <0>;
		compatible = "sandbox,nand";
		nand@0 {
			reg = <0>;
			nand-ecc-mode = "soft";
			sandbox,id = [00 75];
			sandbox,erasesize = <0x4000>;
			sandbox,oobsize = <16>;
			sandbox,pagesize = <512>;
			sandbox,pages = <0x10000>;
			sandbox,err-count = <0>;
			sandbox,err-step-size = <512>;
		};
	};
};
END
mkdir -p ours theirs
for owner in ours theirs; do
	openssl req -x509 -newkey rsa:4096 -nodes -sha256 -subj "/CN=$owner" \
		-keyout $owner/v1.key -out $owner/v1.crt 2>/dev/null
done
cp u-boot.dtb no-key.dtb
cp u-boot.dtb optional-key.dtb
"$tools/fdt_add_pubkey" -a sha256,rsa4096 -k ours -n v1 -r conf u-boot.dtb > /dev/null
"$tools/fdt_add_pubkey" -a sha256,rsa4096 -k ours -n v1 optional-key.dtb > /dev/null

payload() { yes "$1" | head -c 3000 > "$1.bin"; }
uimage() # <type> <payload> <file>
{
	"$tools/mkimage" -A sandbox -O linux -T "$1" -C none -a 0x4000000 -e 0x4000000 \
		-n "$2" -d "$2.bin" "$3" > /dev/null
}
fit() # <payload> <file> [key directory] [type: kernel or ramdisk]
{
	type=${4:-kernel}
	cat > fit.its <<END
/dts-v1/;
/ {
	description = "$type";
	#address-cells = <1>;
	images {
		$type-1 {
			data = /incbin/("$1.bin");
			type = "$type"; arch = "sandbox"; os = "linux"; compression = "none";
			load = <0x4000000>; entry = <0x4000000>;
			hash-1 { algo = "sha256"; };
		};
	};
	configurations {
		default = "conf-1";
		conf-1 {
			$type = "$type-1";
			signature-1 {
				algo = "sha256,rsa4096"; key-name-hint = "v1"; sign-images = "$type";
			};
		};
	};
};
END
	PATH="$(dirname "$dtc"):$PATH" "$tools/mkimage" -f fit.its "$2" > /dev/null
	[ -z "${3:-}" ] || "$tools/mkimage" -F -k "$3" -r "$2" > /dev/null
}

payload GOOD
payload EVIL
payload RAMDISK
fit GOOD signed.itb ours
fit EVIL unsigned.itb
fit EVIL otherkey.itb theirs
fit RAMDISK signed-initrd.itb ours ramdisk
fit EVIL unsigned-initrd.itb '' ramdisk
# One byte of the signed kernel changed.
cp signed.itb changed.itb
offset=$(grep -abo GOOD signed.itb | head -n 1 | cut -d: -f1)
printf E | dd of=changed.itb bs=1 seek=$((offset + 3)) conv=notrunc 2>/dev/null
[ "$(cmp -l signed.itb changed.itb | wc -l)" -eq 1 ]
# Nodes nested deep enough to run a recursive walk out of stack.
python3 - <<'END'
import struct
begin = struct.pack('>I4s', 1, b'a')
body = struct.pack('>II', 1, 0) + begin * 400000 + struct.pack('>I', 2) * 400001 + struct.pack('>I', 9)
size = 56 + len(body)
head = struct.pack('>10I', 0xd00dfeed, size, 56, size, 40, 17, 16, 0, 0, len(body))
open('deep.itb', 'wb').write(head + bytes(16) + body)
END
uimage kernel GOOD flash.img
uimage ramdisk RAMDISK flash-initrd.img
uimage kernel EVIL stick.img
uimage ramdisk EVIL stick-initrd.img

dd if=/dev/zero of=stick bs=1M count=16 2>/dev/null
mkfs.vfat stick > /dev/null
mcopy -i stick ./*.itb ./*.img GOOD.bin ::/
mkdir -p directory
mcopy -s -i stick directory ::/

# A second stick, with a file larger than the RAM of the sandbox.
truncate -s 256M large.bin
truncate -s 300M large-stick
mkfs.vfat large-stick > /dev/null
mcopy -i large-stick large.bin ::/

ubifs=
if command -v mkfs.ubifs > /dev/null; then
	mkdir -p rootfs
	cp flash.img flash-initrd.img rootfs/
	mkfs.ubifs -m 512 -e 15360 -c 200 -r rootfs rootfs.ubifs
	ubifs="host load hostfs - 1000000 rootfs.ubifs; ubi create rootfs 200000;
		ubi write 0x11001000 rootfs \${filesize};"
fi

# "ubi" and "ubifsload" take a host pointer in the sandbox: its RAM starts at 0x10001000.
# K, I and F are where the boot lines put the kernel, the initrd and the FPGA file.
setup="setenv mtdids nand0=nand0; setenv mtdparts mtdparts=nand0:-(rootfs); ubi part rootfs 512;
	host load hostfs - 1000000 flash.img; ubi create kernel_a 8000 static;
	ubi write 0x11001000 kernel_a \${filesize};
	host load hostfs - 1000000 flash-initrd.img; ubi create initrd 8000 static;
	ubi write 0x11001000 initrd \${filesize};
	host load hostfs - 1000000 GOOD.bin; ubi create fpga 8000 static;
	ubi write 0x11001000 fpga \${filesize};
	ubi create empty 8000 static; $ubifs
	mw.b 1000000 0 400000; host load hostfs - 3000000 u-boot.dtb; host bind 0 stick; host bind 1 large-stick;"
stick() { echo "fatload host 0:0 $1 /$2"; }
flash() { echo "ubi read 0x1$(printf %07x $((0x$1 + 0x1000))) $2"; }
K=1000000 I=2000000 F=800000
# The sandbox does not get to the jump without a device tree. The board has none here: it uses ATAGs.
boot() { echo "bootm $1 ${2:--} 3000000"; }

fails=0
count=0
control=u-boot.dtb
run() # <build> <expected: a payload, or refused> <name> <boot line>
{
	log="$work/$1-$(printf %02d "$count").log"
	timeout 60 "$work/$1/u-boot" -d $control -c "$setup echo BOOT LINE; $4; echo BOOT END; md.b 4000000 4" \
		< /dev/null > "$log" 2>&1 || :
	got=refused
	if ! grep -q 'BOOT END' "$log"; then
		got=crashed
	elif sed '1,/BOOT LINE/d' "$log" | grep -q 'Transferring control to Linux'; then
		got=$(sed -n 's/^04000000: .*  \([A-Z.]*\).*/\1/p' "$log")
	fi
	[ "$got" = "$2" ] && return
	fails=$((fails + 1))
	echo "FAILED: $3 [option $1]: want $2, got $got, see $log"
}
check() # <with the options> <without> <name> <boot line>
{
	count=$((count + 1))
	run on "$1" "$3" "$4"
	run off "$2" "$3" "$4"
	echo "$1 | $2 | $3"
}

echo "with the options | without | case"
# A file on the stick
check GOOD GOOD 'signed' "$(stick $K signed.itb) && $(boot $K)"
check GOOD GOOD 'signed, verify=n' "setenv verify n; $(stick $K signed.itb) && $(boot $K)"
for file in unsigned changed otherkey; do
	check refused refused "$file" "$(stick $K $file.itb) && $(boot $K)"
	started=EVIL
	[ $file != changed ] || started=GOOE
	check refused $started "$file, verify=n" "setenv verify n; $(stick $K $file.itb) && $(boot $K)"
done
check refused EVIL 'unsigned, its kernel by name' "$(stick $K unsigned.itb) && $(boot $K:kernel-1)"
check refused refused 'nodes nested 400000 deep' "$(stick $K deep.itb) && $(boot $K)"
control=no-key.dtb
check refused EVIL 'unsigned, and no key in U-Boot' "$(stick $K unsigned.itb) && $(boot $K)"
control=optional-key.dtb
check refused EVIL 'unsigned, and a key that is not required' "$(stick $K unsigned.itb) && $(boot $K)"
control=u-boot.dtb
check refused EVIL 'uImage' "$(stick $K stick.img) && $(boot $K)"
check refused EVIL 'uImage, verify=n' "setenv verify n; $(stick $K stick.img) && $(boot $K)"
check refused GOOD 'signed kernel, initrd not ours' \
	"$(stick $K signed.itb) && $(stick $I stick-initrd.img) && $(boot $K $I)"

check GOOD GOOD 'signed kernel, signed FIT as initrd' \
	"$(stick $K signed.itb) && $(stick $I signed-initrd.itb) && $(boot $K $I)"
check refused GOOD 'signed kernel, unsigned FIT as initrd, verify=n' \
	"setenv verify n; $(stick $K signed.itb) && $(stick $I unsigned-initrd.itb) && $(boot $K $I)"

# The size of what is read
check GOOD GOOD 'file larger than the RAM is not read' \
	"if fatload host 1:0 $K /large.bin; then echo READ; else $(stick $K signed.itb) && $(boot $K); fi"
check GOOD GOOD 'whole file, more than the file, and from its end' \
	"$(stick $K signed.itb) && setenv size \${filesize} &&
	$(stick $K signed.itb) 100000 && test \${filesize} = \${size} &&
	$(stick $K unsigned.itb) 0 \${size} && test \${filesize} = 0 && $(boot $K)"
check GOOD GOOD 'a directory does not load' \
	"if $(stick $K directory); then echo READ; else $(stick $K signed.itb) && $(boot $K); fi"

# Flash, as boot_flash and osmigrate_recovery_boot read it
check GOOD GOOD 'uImage from flash' "$(flash $F fpga) && $(flash $K kernel_a) && $(boot $K)"
check GOOD GOOD 'kernel and initrd from flash' \
	"$(flash $K kernel_a) && $(flash $I initrd) && $(boot $K $I)"
if [ -n "$ubifs" ]; then
	check GOOD GOOD 'kernel and initrd from UBIFS' "ubifsmount ubi0:rootfs &&
		ubifsload 0x11001000 flash.img && ubifsload 0x12001000 flash-initrd.img && $(boot $K $I)"
	check GOOD GOOD 'a file missing from UBIFS does not load' "ubifsmount ubi0:rootfs &&
		if ubifsload 0x11001000 missing.img; then echo READ; else $(flash $K kernel_a) && $(boot $K); fi"
else
	echo 'not run: ubifsload, for lack of mkfs.ubifs'
fi

# Flash after a refused stick
check GOOD GOOD 'refused stick, then flash' \
	"$(stick $K stick.img) && $(boot $K); $(flash $K kernel_a) && $(boot $K)"
check refused EVIL 'stick file still in RAM, empty slot' \
	"$(stick $K stick.img); $(flash $F fpga); $(flash $K empty) && $(boot $K)"
check refused GOOD 'stick file still in RAM, only its header read from flash' \
	"$(stick $K flash.img); $(flash $K kernel_a) 40 && $(boot $K)"
check refused GOOD 'stick file still in RAM, half its header read from flash' \
	"$(stick $K flash.img); $(flash $K kernel_a) 20 && $(boot $K)"
check refused GOOD 'kernel from flash, stick initrd still in RAM' \
	"$(stick $I stick-initrd.img); $(flash $K kernel_a) && $(boot $K $I)"
check refused EVIL 'stick file over a flash read, from the block cache' \
	"$(stick $K stick.img); $(flash $K kernel_a); $(stick $K stick.img) && $(boot $K)"

echo "$count cases, $fails failures"
[ "$fails" -eq 0 ]
