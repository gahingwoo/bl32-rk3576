#!/bin/bash
# Build the Rock 4D firmware and xtest SD image.  Runs on an arm64 host.
# Usage: ci/build.sh <optee|firmware|kernel|xtest|image>
set -euo pipefail

TOP=$(cd "$(dirname "$0")/.." && pwd)
WORK=${WORK:-$TOP/build}
DIST=$WORK/dist
export CROSS_COMPILE=aarch64-linux-gnu-
J=-j$(nproc)

OPTEE_REPO=https://github.com/gahingwoo/optee_os.git
OPTEE_REF=${OPTEE_REF:-b84dd169d87d1cde102c7330a8666bea12297ba0}	# rk3576-otp-huk-next, PR 7841 rework
OTP_FIX_REF=8d5e296cbd5deec259d7f789f43c662dd2d19953	# PR 8253, OTP timeouts
HUK_INDEX=${HUK_INDEX:-0xc0}
CLIENT_REF=32ae379dffc0a1477c5e91b3769fd670a1c252ce
TEST_REF=50f4db80b7a1888a8355a633039a9bcbf769677f
TFA_REF=2a313ed22d237a2eb0de0cdf2480968667c510cb
UBOOT_REF=v2026.04-rc1
KERNEL=7.1
KERNEL_SHA=691f44797fbe790dc8a321604c927087526ad27b6d649925d60f8eed0a2564a0
DDR=https://raw.githubusercontent.com/rockchip-linux/rkbin/08d92ffe436e34eacfcfa6b36307e48ece54c431/bin/rk35/rk3576_ddr_lp4_2112MHz_lp5_2736MHz_v1.09.bin
DDR_SHA=79bdf7eb259274eec83ea2f6330214b0c0035255bc5563746871f6f8ce7cf089

mkdir -p "$WORK" "$DIST"
cd "$WORK"

fetch() { # dir repo ref [depth]
	git init -q "$1"
	git -C "$1" fetch -q --depth "${4:-1}" "$2" "$3"
	git -C "$1" checkout -q FETCH_HEAD
}

do_optee() {
	fetch optee_os "$OPTEE_REPO" "$OPTEE_REF" 10
	cd optee_os
	git config user.name ci
	git config user.email ci@localhost
	git fetch -q --depth 2 https://github.com/OP-TEE/optee_os.git "$OTP_FIX_REF"
	git cherry-pick "$OTP_FIX_REF"

	# Only the rk3576 block: rk3588 defines the same macro
	local cfg=core/arch/arm/plat-rockchip/platform_config.h
	sed -i "/defined(PLATFORM_FLAVOR_rk3576)/,/^#elif/s/\(ROCKCHIP_OTP_HUK_INDEX[[:space:]]*\)0x[0-9a-f]*/\1$HUK_INDEX/" $cfg
	git diff
	git diff --quiet || git commit -qam "ci: rk3576: HUK index $HUK_INDEX"

	make PLATFORM=rockchip-rk3576 CFG_ARM64_core=y \
		CROSS_COMPILE_core=$CROSS_COMPILE CROSS_COMPILE_ta_arm64=$CROSS_COMPILE \
		CFG_USER_TA_TARGETS=ta_arm64 CFG_RK3576_RKRNG=y CFG_CRYPTO_WITH_CE=y \
		CFG_EARLY_CONSOLE=y CFG_EARLY_CONSOLE_BASE=UART0_BASE \
		CFG_EARLY_CONSOLE_SIZE=UART0_SIZE CFG_EARLY_CONSOLE_BAUDRATE=1500000 \
		CFG_EARLY_CONSOLE_CLK_IN_HZ=24000000 \
		DEBUG=1 CFG_TEE_LOGLEVEL=3 "$J"

	# This image must never program a fuse or the RPMB key
	local conf=out/arm-plat-rockchip/conf.mk
	if grep -E '^(CFG_RK3576_PERSIST_HUK|CFG_RPMB_WRITE_KEY)=y' $conf; then
		echo "refusing to build an image that writes one-time state"
		exit 1
	fi
	grep -x CFG_WITH_SOFTWARE_PRNG=n $conf
	grep -x CFG_EARLY_CONSOLE=y $conf
	cp out/arm-plat-rockchip/core/tee.bin "$DIST/"
	{
		echo "optee_os   $OPTEE_REF + $OTP_FIX_REF, HUK index $HUK_INDEX"
		echo "optee_os   built as $(git describe --always --dirty)"
		echo "optee_test $TEST_REF"
		echo "tf-a       $TFA_REF"
		echo "u-boot     $UBOOT_REF"
		echo "linux      $KERNEL"
	} > "$DIST/build-info.txt"
}

do_firmware() {
	fetch tfa https://github.com/TrustedFirmware-A/trusted-firmware-a.git "$TFA_REF"
	make -C tfa PLAT=rk3576 ARCH=aarch64 SPD=opteed DEBUG=1 LOG_LEVEL=40 "$J" bl31
	cp tfa/build/rk3576/debug/bl31/bl31.elf "$DIST/"

	curl -sSfL -o ddr.bin "$DDR"
	echo "$DDR_SHA  ddr.bin" | sha256sum -c
	fetch u-boot https://github.com/u-boot/u-boot.git "$UBOOT_REF"
	export BL31=$DIST/bl31.elf TEE=$DIST/tee.bin ROCKCHIP_TPL=$WORK/ddr.bin
	make -C u-boot rock-4d-rk3576_defconfig
	make -C u-boot "$J"
	cp u-boot/u-boot-rockchip.bin u-boot/u-boot-rockchip-spi.bin "$DIST/"

	# binman only warns about a missing blob, so check OP-TEE is inside
	local rev
	rev=$(git -C optee_os rev-parse --short=7 HEAD)
	for f in "$DIST"/u-boot-rockchip*.bin; do
		grep -qa "$rev" "$f" || { echo "OP-TEE $rev not in $f"; exit 1; }
	done
}

do_kernel() {
	curl -sSfLO "https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-$KERNEL.tar.xz"
	echo "$KERNEL_SHA  linux-$KERNEL.tar.xz" | sha256sum -c
	tar xf "linux-$KERNEL.tar.xz"
	cd "linux-$KERNEL"
	export ARCH=arm64
	make defconfig
	./scripts/config -e TEE -e OPTEE -e BLK_DEV_INITRD -e RD_GZIP -e DEVTMPFS \
		-e SERIAL_8250_DW -d DEBUG_INFO_BTF -d MODULES
	make olddefconfig
	grep -x CONFIG_OPTEE=y .config
	grep -x CONFIG_SERIAL_8250_DW=y .config
	make "$J" Image rockchip/rk3576-rock-4d.dtb
	cp arch/arm64/boot/Image "$DIST/"
	dtc -@ -I dts -O dtb -o "$WORK/optee.dtbo" "$TOP/out/rk3576-optee.dts"
	fdtoverlay -i arch/arm64/boot/dts/rockchip/rk3576-rock-4d.dtb \
		-o "$DIST/rk3576-rock-4d.dtb" "$WORK/optee.dtbo"
	fdtget "$DIST/rk3576-rock-4d.dtb" /firmware/optee compatible
}

do_xtest() {
	fetch optee_client https://github.com/OP-TEE/optee_client.git "$CLIENT_REF"
	make -C optee_client WITH_TEEACL=0 "$J"
	fetch optee_test https://github.com/OP-TEE/optee_test.git "$TEST_REF"
	make -C optee_test "$J" CFG_USER_TA_TARGETS=ta_arm64 O="$WORK/optee_test/out" \
		TA_DEV_KIT_DIR="$WORK/optee_os/out/arm-plat-rockchip/export-ta_arm64" \
		OPTEE_CLIENT_EXPORT="$WORK/optee_client/out/export/usr"

	local r=$WORK/rootfs
	rm -rf "$r"
	mkdir -p "$r"/{bin,sbin,dev,proc,sys,tmp,run,var/lib/tee,lib/optee_armtz,usr/lib/tee-supplicant/plugins}
	cp /bin/busybox "$r/bin/"
	for a in $("$r/bin/busybox" --list); do
		[ "$a" = busybox ] || ln -sf busybox "$r/bin/$a"
	done
	cp optee_client/out/export/usr/sbin/tee-supplicant "$r/bin/"
	cp optee_test/out/xtest/xtest "$r/bin/"
	cp -a optee_client/out/export/usr/lib/libteec.so* "$r/lib/"
	find optee_test/out -name '*.ta' -exec cp {} "$r/lib/optee_armtz/" \;
	# Used by regression_1033
	find optee_test/out -name '*.plugin' -exec cp {} "$r/usr/lib/tee-supplicant/plugins/" \;
	for b in xtest tee-supplicant; do
		LD_LIBRARY_PATH=$r/lib ldd "$r/bin/$b" | grep -oE '/[^ ]+' | grep -v "^$r" |
			xargs -I{} cp -Ln {} "$r/lib/"
	done
	install -m 755 "$TOP/ci/init" "$r/init"
	cp "$DIST/build-info.txt" "$r/"

	echo "TAs: $(ls "$r/lib/optee_armtz" | wc -l)"
	[ "$(ls "$r/lib/optee_armtz" | wc -l)" -ge 20 ]
	ls "$r"/usr/lib/tee-supplicant/plugins/*.plugin
	# Both binaries must load with only what is in the image
	sudo chroot "$r" /bin/xtest -h 2>&1 | tee xtest-h.txt || true
	grep -qi usage xtest-h.txt
	sudo chroot "$r" /bin/tee-supplicant -h 2>&1 | tee supp-h.txt || true
	grep -qi usage supp-h.txt

	(cd "$r" && find . | cpio -o -H newc -R 0:0 --quiet) | gzip -9 > "$DIST/initramfs.cpio.gz"
}

do_image() {
	local img=$DIST/optee-xtest-rock4d.img
	mkimage -A arm64 -T script -C none -d "$TOP/ci/boot.cmd" "$WORK/boot.scr"
	truncate -s 144M "$img"
	echo 'start=32768, type=c, bootable' | sfdisk -q "$img"
	truncate -s 128M "$WORK/fat.img"
	mkfs.vfat -F 32 -n XTEST "$WORK/fat.img"
	mcopy -i "$WORK/fat.img" "$WORK/boot.scr" "$DIST/Image" \
		"$DIST/rk3576-rock-4d.dtb" "$DIST/initramfs.cpio.gz" ::
	mdir -i "$WORK/fat.img" ::
	dd if="$WORK/fat.img" of="$img" bs=1M seek=16 conv=notrunc status=none
	dd if="$DIST/u-boot-rockchip.bin" of="$img" bs=512 seek=64 conv=notrunc status=none
	sfdisk -l "$img"

	mkdir -p "$WORK/upload"
	xz -T0 -c "$img" > "$WORK/upload/optee-xtest-rock4d.img.xz"
	cp "$DIST"/{u-boot-rockchip-spi.bin,tee.bin,bl31.elf,build-info.txt} "$WORK/upload/"
	(cd "$WORK/upload" && sha256sum -- * > SHA256SUMS && cat SHA256SUMS)
}

"do_$1"
