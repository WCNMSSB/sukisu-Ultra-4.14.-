#!/usr/bin/env bash
# Package build output: AnyKernel3 flashable zip and, optionally, a boot image.

set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

KERNEL_DIR=${KERNEL_DIR:?KERNEL_DIR must be set}
WORKSPACE=${WORKSPACE:-$(cd "${KERNEL_DIR}/.." && pwd)}
ARCH=${ARCH:-arm64}
BOOT_OUT="${KERNEL_DIR}/out/arch/${ARCH}/boot"
AK3="${WORKSPACE}/AnyKernel3"
AK3_ZIP="${WORKSPACE}/AnyKernel3-PICO-Neo3.zip"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

make_anykernel3() {
	group "Building PICO Neo 3 AnyKernel3 package"
	rm -rf "$AK3" "$AK3_ZIP"

	if is_true "${USE_CUSTOM_ANYKERNEL3:-false}"; then
		local src=${CUSTOM_ANYKERNEL3_SOURCE:?CUSTOM_ANYKERNEL3_SOURCE required}
		case "$src" in
			*.tar.gz | *.tgz)
				fetch "$src" "${WORKSPACE}/ak3.tar.gz"
				extract_archive "${WORKSPACE}/ak3.tar.gz" "$AK3" ;;
			*.zip)
				fetch "$src" "${WORKSPACE}/ak3.zip"
				extract_archive "${WORKSPACE}/ak3.zip" "$AK3" ;;
			*git*)
				retry 3 git clone -q --depth=1 ${CUSTOM_ANYKERNEL3_BRANCH:+-b "$CUSTOM_ANYKERNEL3_BRANCH"} \
					"$src" "$AK3" || die "failed to clone ${src}" ;;
			*)
				fetch "$src" "${WORKSPACE}/ak3.zip"
				extract_archive "${WORKSPACE}/ak3.zip" "$AK3" ;;
		esac
	else
		retry 3 git clone -q --depth=1 https://github.com/osm0sis/AnyKernel3 "$AK3" \
			|| die "failed to clone AnyKernel3"
	fi

	[ -f "${AK3}/anykernel.sh" ] || die "AnyKernel3 template is missing anykernel.sh"
	[ -f "${AK3}/META-INF/com/google/android/update-binary" ] || die "AnyKernel3 installer metadata is missing"

	# Device guard and partition auto-detection. AK3 preserves the stock ramdisk bytes.
	python3 - "${AK3}/anykernel.sh" <<'PYAK'
from pathlib import Path
import re, sys
p = Path(sys.argv[1])
s = p.read_text()
def set_line(pattern, replacement, label):
    global s
    ns, n = re.subn(pattern, lambda _m: replacement, s, count=1, flags=re.M)
    if n != 1:
        raise SystemExit(f"could not set {label} in anykernel.sh (matches={n})")
    s = ns
set_line(r'^kernel\.string=.*$', 'kernel.string=PICO Neo 3 WCNMSSBKernel-neo3', 'kernel.string')
set_line(r'^do\.devicecheck=.*$', 'do.devicecheck=1', 'do.devicecheck')
set_line(r'^device\.name1=.*$', 'device.name1=PICOA7H10', 'device.name1')
for i in range(2, 10):
    s = re.sub(rf'^device\.name{i}=.*$', f'device.name{i}=', s, flags=re.M)
set_line(r'^BLOCK=.*$', 'BLOCK=auto;', 'BLOCK')
set_line(r'^IS_SLOT_DEVICE=.*$', 'IS_SLOT_DEVICE=auto;', 'IS_SLOT_DEVICE')
# Remove the upstream Nexus example ramdisk edits; keep the generic boot flow.
# Keep the stock ramdisk compressed bytes untouched; only replace the kernel Image.
s, n = re.subn(r"(?m)^dump_boot;\s*(?:#.*)?$", "split_boot;", s, count=1)
if n != 1:
    raise SystemExit("could not replace dump_boot with split_boot in anykernel.sh")
s, n = re.subn(r"(?ms)^# init\.rc\s*$.*?^write_boot;\s*(?:#.*)?$", "flash_boot;\n", s, count=1)
if n != 1:
    raise SystemExit("could not remove upstream ramdisk edits and select flash_boot")
if re.search(r"init\.tuna|fstab\.tuna|omap_hsmmc", s, re.I):
    raise SystemExit("foreign OMAP/Tuna ramdisk edits remain in AnyKernel script")
p.write_text(s)
PYAK

	cp "${BOOT_OUT}/${KERNEL_IMAGE_NAME}" "${AK3}/" \
		|| die "kernel image missing at ${BOOT_OUT}/${KERNEL_IMAGE_NAME}"
	rm -rf "${AK3}/.git" "${AK3}/.github" "${AK3}/README.md"
	[ -f "${AK3}/LICENSE" ] || die "AnyKernel3 LICENSE is missing"
	( cd "$AK3" && zip -qr9 "$AK3_ZIP" . -x '.git/*' '.github/*' 'README.md' '*placeholder' )
	[ -s "$AK3_ZIP" ] || die "AnyKernel3 ZIP was not produced"
	ok "AnyKernel3 ZIP ready: $(du -h "$AK3_ZIP" | cut -f1)"
	endgroup
}
make_boot_image() {
	is_true "${BUILD_BOOT_IMG:-false}" || return 0
	group "Repacking boot image"

	local tools="${WORKSPACE}/tools"
	[ -x "${tools}/unpack_bootimg.py" ] || [ -f "${tools}/unpack_bootimg.py" ] \
		|| die "mkbootimg tools not found at ${tools}"

	local source_boot=${SOURCE_BOOT_IMAGE:?SOURCE_BOOT_IMAGE required}
	if [[ "$source_boot" == http://* || "$source_boot" == https://* ]]; then
		fetch "$source_boot" "${WORKSPACE}/boot-source.img"
	else
		local source_path="$source_boot"
		[ -f "$source_path" ] || source_path="${REPO_ROOT}/${source_boot}"
		[ -s "$source_path" ] || die "official source boot image not found: ${SOURCE_BOOT_IMAGE}"
		cp "$source_path" "${WORKSPACE}/boot-source.img"
		info "using repository boot image: ${source_path}"
	fi

	cd "$WORKSPACE"
	local fmt
	fmt=$(python3 "${tools}/unpack_bootimg.py" --boot_img boot-source.img --format mkbootimg) \
		|| die "failed to read the source boot image"
	info "source boot image args: ${fmt}"

	python3 "${tools}/unpack_bootimg.py" --boot_img boot-source.img >/dev/null \
		|| die "failed to unpack the source boot image"

	cp "${BOOT_OUT}/${KERNEL_IMAGE_NAME}" "${WORKSPACE}/out/kernel" \
		|| die "could not stage the new kernel into the unpacked ramdisk"

	# shellcheck disable=SC2086
	python3 "${tools}/mkbootimg.py" $fmt -o boot.img || die "mkbootimg failed"
	[ -s "${WORKSPACE}/boot.img" ] || die "boot.img was not produced"

	ok "boot.img built ($(du -h "${WORKSPACE}/boot.img" | cut -f1))"
	export_env MAKE_BOOT_IMAGE_IS_OK true
	endgroup
}

write_summary() {
	summary ""
	summary "### Build artifacts"
	summary ""
	summary "| Artifact | Size |"
	summary "| --- | --- |"
	local f
	for f in "${BOOT_OUT}/${KERNEL_IMAGE_NAME}" "${BOOT_OUT}/dtbo.img" "${WORKSPACE}/boot.img" "${AK3_ZIP}"; do
		[ -f "$f" ] && summary "| \`$(basename "$f")\` | $(du -h "$f" | cut -f1) |"
	done
	summary ""
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
	case "${1:-all}" in
		anykernel3) make_anykernel3 ;;
		bootimg)    make_boot_image ;;
		all)        make_anykernel3; make_boot_image; write_summary ;;
		*) die "unknown package step '$1'" ;;
	esac
fi
