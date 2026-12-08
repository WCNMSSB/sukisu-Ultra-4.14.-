#!/usr/bin/env bash
# Fetch the compiler toolchain and export the make flags that use it.

set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORKSPACE=${WORKSPACE:?WORKSPACE must be set}

CLANG_DIR="${WORKSPACE}/clang"
GCC64_DIR="${WORKSPACE}/gcc-64"
GCC32_DIR="${WORKSPACE}/gcc-32"

AOSP_CLANG_BASE="https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86"

# Known-good AOSP clang branch/version pairs, verified 2026-07-27.
#
# This table exists because the AOSP prebuilt repo is a minefield: every
# kernel-build branch lists *every* clang version directory in its tree, but
# only the one or two it was actually cut for contain a real toolchain. The
# rest are either absent or contain nothing but a `.keep` placeholder, and the
# generated tarball for those downloads happily with HTTP 200 -- it is just a
# valid, ~165-byte, empty archive. So a typo'd version does not 404; it
# produces an empty clang/ directory and a baffling "clang: not found" later.
#
#   branch                    version     approx clang
#   main-kernel               r596125     newest
#   main-kernel-2026          r584948c
#   main-kernel-2025          r547379     <- default
#   main-kernel-2025          r536225
#   main-kernel-build-2024    r510928
#   master-kernel-build-2022  r450784e    last of the master-* era
#
# Note the branch naming changed twice: master-kernel-build-YYYY became
# main-kernel-build-YYYY in 2023, then main-kernel-YYYY from 2025 on.
clang_known_good() {
	case "$1/$2" in
		main-kernel/r596125 | \
		main-kernel/r547379 | \
		main-kernel-2026/r584948c | \
		main-kernel-2025/r547379 | \
		main-kernel-2025/r536225 | \
		main-kernel-build-2024/r510928 | \
		main-kernel-build-2023/r498229b | \
		master-kernel-build-2022/r450784e | \
		master-kernel-build-2021/r416183b) return 0 ;;
		*) return 1 ;;
	esac
}

setup_clang() {
    rm -rf "$CLANG_DIR"; mkdir -p "$CLANG_DIR"

    if is_true "${USE_SYSTEM_CLANG:-false}"; then
        die "USE_SYSTEM_CLANG is disabled for this profile; use the pinned LLVM 14.0.6 archive"
    fi

    if is_true "${USE_CUSTOM_CLANG:-false}"; then
        group "Downloading official LLVM 14.0.6 toolchain"
        local archive="${WORKSPACE}/llvm-14.0.6-x86_64.tar.xz"
        local urls=(
            "${CUSTOM_CLANG_SOURCE:?CUSTOM_CLANG_SOURCE required}"
            "https://www.kernel.org/pub/tools/llvm/files/llvm-14.0.6-x86_64.tar.xz"
        )
        rm -f "$archive"
        local downloaded=false url
        for url in "${urls[@]}"; do
            info "trying LLVM mirror: ${url}"
            if retry 3 curl --fail --location --show-error --silent \
                --connect-timeout 30 --max-time 1800 \
                --retry 3 --retry-all-errors --retry-delay 5 \
                -o "$archive" "$url" && [ -s "$archive" ]; then
                downloaded=true
                break
            fi
            rm -f "$archive"
            warn "LLVM mirror failed; trying the next official mirror"
        done
        [ "$downloaded" = true ] || die "could not download LLVM 14.0.6 from either kernel.org mirror"

        # Reject HTML/error pages and truncated downloads before extraction.
        xz -t "$archive" || die "LLVM archive failed xz integrity validation"
        tar -tJf "$archive" >/dev/null || die "LLVM archive is not a readable tar.xz file"
        extract_archive "$archive" "$CLANG_DIR"

        local clang_file clang_bin
        clang_file=$(find "$CLANG_DIR" -path '*/bin/clang' -print -quit)
        [ -n "$clang_file" ] || die "LLVM archive extracted but bin/clang was not found"
        clang_bin=$(dirname "$clang_file")
        [ -x "${clang_bin}/ld.lld" ] || die "LLVM archive is missing bin/ld.lld"

        local clang_ver lld_ver
        clang_ver=$("${clang_bin}/clang" --version | head -n1)
        lld_ver=$("${clang_bin}/ld.lld" --version | head -n1)
        [[ "$clang_ver" == *"14.0.6"* ]] || die "expected Clang 14.0.6, found: ${clang_ver}"
        [[ "$lld_ver" == *"14.0.6"* ]] || die "expected LLD 14.0.6, found: ${lld_ver}"

        # These LLVM utilities are consumed by Kbuild and packaging/debug steps.
        local tool
        # kernel.org's slim LLVM archive does not ship llvm-size or llvm-ranlib.
        # Neither is required by this profile's Kbuild/tooling path.
        for tool in clang clang++ ld.lld llvm-ar llvm-nm llvm-objcopy llvm-objdump llvm-readelf llvm-strip; do
            [ -x "${clang_bin}/${tool}" ] || die "LLVM 14.0.6 toolchain is incomplete: ${tool} is missing"
        done

        export_env CLANG_PATH "$clang_bin"
        ok "clang ready: ${clang_ver}"
        ok "lld ready: ${lld_ver}"
        summary "| Compiler | \`${clang_ver}\` |"
        summary "| Linker | \`${lld_ver}\` |"
        summary "| LLVM bin | \`${clang_bin}\` |"
        endgroup
        return 0
    fi

    die "No Clang toolchain selected. Set USE_CUSTOM_CLANG=true."
}

# AOSP's GCC 4.9 prebuilts are still the binutils of choice for pre-5.x trees
# that cannot yet use LLVM's integrated assembler.
setup_gcc() {
	local gcc_tag=${AOSP_GCC_TAG:-android-12.1.0_r27}

	if is_true "${USE_CUSTOM_GCC_64:-false}"; then
		group "Downloading custom GCC (arm64)"
		fetch_toolchain_generic "${CUSTOM_GCC_64_SOURCE}" "${CUSTOM_GCC_64_BRANCH:-}" "$GCC64_DIR"
		export_env GCC_64 "CROSS_COMPILE=${GCC64_DIR}/bin/${CUSTOM_GCC_64_BIN:-aarch64-linux-android-}"
		endgroup
	elif is_true "${ENABLE_GCC_ARM64:-false}"; then
		group "Downloading AOSP ARM64 binutils (GCC-4.9 prebuilt package)"
		mkdir -p "$GCC64_DIR"
		fetch "https://android.googlesource.com/platform/prebuilts/gcc/linux-x86/aarch64/aarch64-linux-android-4.9/+archive/refs/tags/${gcc_tag}.tar.gz" \
			"${WORKSPACE}/gcc-aarch64.tar.gz"
		extract_archive "${WORKSPACE}/gcc-aarch64.tar.gz" "$GCC64_DIR"
		# Android's 12.1.0_r27 AOSP GCC-4.9 directory no longer ships GCC.
		# It contains the GNU binutils needed by an LLVM/Clang kernel build.
		for tool in ar as ld nm objcopy objdump readelf strip; do
			[ -x "${GCC64_DIR}/bin/aarch64-linux-android-${tool}" ] || die "AOSP ARM64 binutils archive is incomplete: aarch64-linux-android-${tool} missing"
		done
		export_env GCC_64 "CROSS_COMPILE=${GCC64_DIR}/bin/aarch64-linux-android-"
		endgroup
	fi

	if is_true "${USE_CUSTOM_GCC_32:-false}"; then
		group "Downloading custom GCC (arm32)"
		fetch_toolchain_generic "${CUSTOM_GCC_32_SOURCE}" "${CUSTOM_GCC_32_BRANCH:-}" "$GCC32_DIR"
		export_env GCC_32 "CROSS_COMPILE_ARM32=${GCC32_DIR}/bin/${CUSTOM_GCC_32_BIN:-arm-linux-androideabi-}"
		endgroup
	elif is_true "${ENABLE_GCC_ARM32:-false}"; then
		group "Downloading AOSP ARM32 binutils (GCC-4.9 prebuilt package)"
		mkdir -p "$GCC32_DIR"
		fetch "https://android.googlesource.com/platform/prebuilts/gcc/linux-x86/arm/arm-linux-androideabi-4.9/+archive/refs/tags/${gcc_tag}.tar.gz" \
			"${WORKSPACE}/gcc-arm.tar.gz"
		extract_archive "${WORKSPACE}/gcc-arm.tar.gz" "$GCC32_DIR"
		# Android's 12.1.0_r27 AOSP GCC-4.9 directory no longer ships GCC.
		# It contains the GNU binutils needed by an LLVM/Clang kernel build.
		for tool in ar as ld nm objcopy objdump readelf strip; do
			[ -x "${GCC32_DIR}/bin/arm-linux-androideabi-${tool}" ] || die "AOSP ARM32 binutils archive is incomplete: arm-linux-androideabi-${tool} missing"
		done
		export_env GCC_32 "CROSS_COMPILE_ARM32=${GCC32_DIR}/bin/arm-linux-androideabi-"
		endgroup
	fi
}

fetch_toolchain_generic() {
	local src=$1 branch=$2 dest=$3
	rm -rf "$dest"; mkdir -p "$dest"
	case "$src" in
		*.tar.gz | *.tgz | *.tar.xz | *.tar.zst)
			local ext="${src##*/}"; ext="${ext#*.}"
			fetch "$src" "${WORKSPACE}/tc.${ext}"
			extract_archive "${WORKSPACE}/tc.${ext}" "$dest" ;;
		*.zip)
			fetch "$src" "${WORKSPACE}/tc.zip"
			extract_archive "${WORKSPACE}/tc.zip" "$dest" ;;
		*git*)
			retry 3 git clone -q --depth=1 ${branch:+-b "$branch"} "$src" "$dest" \
				|| die "failed to clone ${src}" ;;
		*)
			fetch "$src" "${WORKSPACE}/tc.zip"
			extract_archive "${WORKSPACE}/tc.zip" "$dest" ;;
	esac
}

# mkbootimg is only needed when repacking a boot image.
setup_mkbootimg() {
	is_true "${BUILD_BOOT_IMG:-false}" || return 0
	group "Downloading mkbootimg tools"
	local dir="${WORKSPACE}/tools"
	rm -rf "$dir"
	retry 3 git clone -q --depth=1 -b android-12.1.0_r27 \
		https://android.googlesource.com/platform/system/tools/mkbootimg "$dir" \
		|| die "failed to clone mkbootimg"
	ok "mkbootimg ready"
	endgroup
}

# Pixel 4's overlay sources rely on the downstream DTC shipped with the
# matching Google kernel branch. The in-tree/upstream DTC rejects references
# such as &spmi_bus when compiling a standalone DT overlay.
setup_floral_dtc() {
	[ "${KERNEL_CONFIG:-}" = "floral_defconfig" ] || return 0
	group "Downloading Pixel 4 device-tree tools"
	local dir="${WORKSPACE}/floral-tools"
	local encoded="${dir}/dtc.b64"
	mkdir -p "$dir"
	fetch "https://android.googlesource.com/platform/prebuilts/misc/+/refs/heads/android-msm-coral-4.14-android13/linux-x86/dtc/dtc?format=TEXT" "$encoded"
	base64 --decode "$encoded" >"${dir}/dtc"
	chmod +x "${dir}/dtc"
	"${dir}/dtc" --version

	# The floral default build also produces dtbo.img even when the action only
	# packages the kernel Image.  Its Makefile invokes mkdtimg by name, so put
	# the matching AOSP prebuilt on PATH as well as supplying DTC_EXT.
	encoded="${dir}/mkdtimg.b64"
	fetch "https://android.googlesource.com/platform/prebuilts/misc/+/refs/heads/android-msm-coral-4.14-android13/linux-x86/libufdt/mkdtimg?format=TEXT" "$encoded"
	base64 --decode "$encoded" >"${dir}/mkdtimg"
	chmod +x "${dir}/mkdtimg"
	[ -x "${dir}/mkdtimg" ] || die "downloaded mkdtimg is not executable"
	export_env CLANG_PATH "${CLANG_PATH:-${CLANG_DIR}/bin}:${dir}"
	export_env CUSTOM_CMDS "${CUSTOM_CMDS:-} DTC_EXT=${dir}/dtc"
	ok "Pixel 4 downstream DTC and mkdtimg ready"
	endgroup
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
	setup_clang
	setup_gcc
	setup_floral_dtc
	setup_mkbootimg
fi
