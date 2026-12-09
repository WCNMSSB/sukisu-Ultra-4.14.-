#!/usr/bin/env bash
# Kernel source patching: SUSFS, path_umount backport, hide_stuff, manual hooks.

set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

KERNEL_DIR=${KERNEL_DIR:?KERNEL_DIR must point at the kernel source tree}
WORKSPACE=${WORKSPACE:-$(cd "${KERNEL_DIR}/.." && pwd)}
REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

# ============================================================ Neo3 patches

neo3_productconfig_compat_apply() {
        python3 - "${KERNEL_DIR}" <<'PY'
from pathlib import Path
import re
import sys

root = Path(sys.argv[1])

pattern = re.compile(
    r'(?m)^([ \t]*)#[ \t]*include[ \t]*'
    r'[<"]config/ProductConfig\.h[>"][ \t]*(?://.*|/\*.*?\*/[ \t]*)?$'
)

replacement = (
    "#if defined(__has_include)\n"
    "#  if __has_include(<config/ProductConfig.h>)\n"
    "#    include <config/ProductConfig.h>\n"
    "#  endif\n"
    "#else\n"
    "#  include <config/ProductConfig.h>\n"
    "#endif"
)

skip_dirs = {".git", "out", "build", ".repo"}
changed = []

for path in root.rglob("*"):
    if not path.is_file() or path.suffix not in {".c", ".h"}:
        continue

    if any(part in skip_dirs for part in path.relative_to(root).parts):
        continue

    try:
        text = path.read_text()
    except (UnicodeDecodeError, OSError):
        continue

    updated, count = pattern.subn(replacement, text)

    if count:
        path.write_text(updated)
        changed.append(str(path.relative_to(root)))

if not changed:
    print("No unguarded ProductConfig.h includes found")
else:
    print("ProductConfig.h compatibility applied to:")
    for name in changed:
        print("  " + name)
PY
}

neo3_local_patches_apply() {
        group "Applying Neo3 local compatibility patches"

        local patch_name patch_file

        for patch_name in \
                neo3-llvm-ias.patch \
                neo3-vdso-note.patch \
                neo3-aes-ias.patch
        do
                patch_file="${REPO_ROOT}/patches/${patch_name}"

                [ -f "$patch_file" ] || die "patch not found: ${patch_file}"

                info "Applying ${patch_name}"

                ( cd "$KERNEL_DIR" && apply_patch "$patch_file" 1 ) \
                        || die "Failed to apply ${patch_name}"
        done

        neo3_productconfig_compat_apply

        ok "Neo3 local patches applied"
        endgroup
}

# ====================================================================== SUSFS

susfs_branch_for() {
        case "$1" in
                4.9)  echo "kernel-4.9" ;;
                4.14) echo "kernel-4.14" ;;
                4.19) echo "kernel-4.19" ;;
                5.4)  echo "kernel-5.4" ;;
                5.10) echo "gki-android12-5.10" ;;
                5.15) echo "gki-android13-5.15" ;;
                6.1)  echo "gki-android14-6.1" ;;
                6.6)  echo "gki-android15-6.6" ;;
                6.12) echo "gki-android16-6.12" ;;
                *)    echo "" ;;
        esac
}

susfs_apply() {
        local repo=${SUSFS_REPO:-https://gitlab.com/simonpunk/susfs4ksu.git}
        local branch=${SUSFS_BRANCH:-auto}
        local kver
        kver=$(kernel_version "$KERNEL_DIR") || die "cannot read kernel version from ${KERNEL_DIR}/Makefile"

        group "Applying SUSFS"

        if [ "$branch" = "auto" ]; then
                branch=$(susfs_branch_for "$kver")
                [ -n "$branch" ] || die "no susfs4ksu branch is known for kernel ${kver}; set SUSFS_BRANCH explicitly.
       Available: $(git ls-remote --heads "$repo" | awk '{print $2}' | sed 's@refs/heads/@@' | tr '\n' ' ')"
                info "kernel ${kver} -> susfs branch '${branch}'"
        fi

        ref_exists "$repo" "$branch" \
                || die "susfs4ksu has no branch '${branch}'.
       Available: $(git ls-remote --heads "$repo" | awk '{print $2}' | sed 's@refs/heads/@@' | tr '\n' ' ')"

        local susfs_dir="${WORKSPACE}/susfs4ksu"
        rm -rf "$susfs_dir"
        retry 3 git clone -q --depth=1 -b "$branch" "$repo" "$susfs_dir" \
                || die "failed to clone ${repo} @ ${branch}"

        local kp="${susfs_dir}/kernel_patches"
        [ -d "$kp" ] || die "unexpected susfs4ksu layout: ${kp} missing"

        info "copying SUSFS sources into the kernel tree"
        cp -v "${kp}/fs/"*.c "${KERNEL_DIR}/fs/" 2>/dev/null || true
        cp -v "${kp}/include/linux/"*.h "${KERNEL_DIR}/include/linux/" 2>/dev/null || true

        local kernel_patch="${kp}/50_add_susfs_in_${branch}.patch"
        [ -f "$kernel_patch" ] || {
                kernel_patch=$(find "$kp" -maxdepth 1 -name '50_add_susfs_in_*.patch' | head -n1)
        }
        [ -n "$kernel_patch" ] && [ -f "$kernel_patch" ] \
                || die "no 50_add_susfs_in_*.patch found in ${kp}"

        local patch_to_apply="$kernel_patch"
        if [ -f "${KERNEL_DIR}/include/linux/mount.h" ] &&
           [ -f "${KERNEL_DIR}/include/linux/sched.h" ] &&
           ! grep -q 'ANDROID_KABI_RESERVE' "${KERNEL_DIR}/include/linux/mount.h" &&
           ! grep -q 'ANDROID_KABI_RESERVE' "${KERNEL_DIR}/include/linux/sched.h"; then
                patch_to_apply="${WORKSPACE}/50_add_susfs_in_${branch}_no-kabi.patch"
                python3 - "$kernel_patch" "$patch_to_apply" <<'PYBLOCK'
from pathlib import Path
import re
import sys

src, dst = map(Path, sys.argv[1:])
text = src.read_text()
blocks = re.split(r'(?=^diff --git )', text, flags=re.M)
kept = []

for block in blocks:
    if re.search(
        r'^diff --git a/include/linux/(?:mount|sched)\.h b/include/linux/(?:mount|sched)\.h$',
        block,
        re.M
    ):
        continue
    kept.append(block)

dst.write_text(''.join(kept))
print(f"Created non-KABI SUSFS patch: {dst}")
PYBLOCK
        fi

        ( cd "$KERNEL_DIR" && apply_patch "$patch_to_apply" 1 ) \
                || die "the SUSFS kernel patch did not apply cleanly. Check the [patch-debug] Hunk details above; detected kernel ${kver}, branch '${branch}'."

        if [ "$patch_to_apply" != "$kernel_patch" ]; then
                python3 - "${KERNEL_DIR}" <<'PYBLOCK'
from pathlib import Path
import re
import sys

root = Path(sys.argv[1])

mount = root / 'include/linux/mount.h'
text = mount.read_text()

if 'susfs_mnt_id_backup' not in text:
    pattern = re.compile(r'(struct vfsmount\s*\{[\s\S]*?)(\tvoid \*data;)')
    match = pattern.search(text)

    if not match:
        raise SystemExit(
            'SUSFS Neo3 adaptation: vfsmount data member anchor not found'
        )

    addition = (
        '#ifdef CONFIG_KSU_SUSFS\n'
        '\tu64 susfs_mnt_id_backup;\n'
        '#endif\n'
    )

    text = text[:match.start(2)] + addition + text[match.start(2):]
    mount.write_text(text)

sched = root / 'include/linux/sched.h'
text = sched.read_text()

if 'susfs_task_state' not in text or 'susfs_last_fake_mnt_id' not in text:
    marker = '\trandomized_struct_fields_end'

    if marker not in text:
        raise SystemExit(
            'SUSFS Neo3 adaptation: randomized_struct_fields_end anchor not found'
        )

    fields = (
        '#ifdef CONFIG_KSU_SUSFS\n'
        '\tu64 susfs_task_state;\n'
        '\tu64 susfs_last_fake_mnt_id;\n'
        '#endif\n'
    )

    text = text.replace(marker, fields + marker, 1)
    sched.write_text(text)

print('Applied non-KABI SUSFS fields to vfsmount and task_struct')
PYBLOCK
        fi

        # Neo3: add missing inode and super_block KABI members required by SUSFS.
        python3 - "${KERNEL_DIR}" <<'PYBLOCK'
from pathlib import Path
import re
import sys

root = Path(sys.argv[1])
header = root / "include/linux/fs.h"

if not header.is_file():
    raise SystemExit(f"SUSFS Neo3 compatibility: missing {header}")

text = header.read_text()


def add_struct_fields(source, struct_name, field_names):
    match = re.search(
        r'\bstruct\s+' + re.escape(struct_name) + r'\s*\{',
        source
    )

    if not match:
        raise SystemExit(
            f"SUSFS Neo3 compatibility: struct {struct_name} not found"
        )

    brace = source.find("{", match.start())
    depth = 0
    end = -1

    for i in range(brace, len(source)):
        if source[i] == "{":
            depth += 1
        elif source[i] == "}":
            depth -= 1
            if depth == 0:
                end = i
                break

    if end < 0:
        raise SystemExit(
            f"SUSFS Neo3 compatibility: struct {struct_name} closing brace not found"
        )

    body = source[brace + 1:end]
    missing = [
        name for name in field_names
        if not re.search(r'\b' + re.escape(name) + r'\b', body)
    ]

    if not missing:
        print(f"{struct_name}: all required fields already exist")
        return source

    fields = "\n#ifdef CONFIG_KSU_SUSFS\n"

    for name in missing:
        fields += "\tu64 " + name + ";\n"

    fields += "#endif\n"

    source = source[:end].rstrip() + fields + source[end:]

    print(
        f"{struct_name}: added " + ", ".join(missing)
    )

    return source


text = add_struct_fields(
    text,
    "inode",
    [
        "android_kabi_reserved1",
        "android_kabi_reserved2",
    ],
)

text = add_struct_fields(
    text,
    "super_block",
    [
        "android_kabi_reserved1",
        "android_kabi_reserved2",
        "android_kabi_reserved3",
    ],
)

header.write_text(text)
print("SUSFS Neo3 KABI compatibility completed")
PYBLOCK

        local ksu_dir="${KERNEL_DIR}/${KSU_DIR:-KernelSU}"
        local ksu_patch="${kp}/KernelSU/10_enable_susfs_for_ksu.patch"

        if susfs_is_bundled; then
                info "${KSU_NAME:-the selected variant} already bundles SUSFS at ref '${KSU_REF_RESOLVED:-}'; skipping 10_enable_susfs_for_ksu.patch"
        elif [ ! -d "$ksu_dir" ]; then
                warn "KernelSU directory ${ksu_dir} not found; skipping the KernelSU-side SUSFS patch"
        elif [ ! -f "$ksu_patch" ]; then
                warn "branch ${branch} ships no KernelSU/10_enable_susfs_for_ksu.patch; skipping"
        else
                ( cd "$ksu_dir" && apply_patch "$ksu_patch" 1 ) || {
                        warn "the KernelSU-side SUSFS patch did not apply."
                        warn "susfs4ksu's non-GKI branches were last updated in early 2025 and still"
                        warn "target the old flat KernelSU layout; modern forks have since moved to a"
                        warn "modular kernel/ tree. Try a variant/ref whose layout matches, or a fork"
                        warn "that bundles SUSFS itself (e.g. KSU_VARIANT=sukisu-ultra KSU_REF=builtin)."
                        die "SUSFS integration failed"
                }
        fi

        local sv
        sv=$(sed -nE 's/.*SUSFS_VERSION[[:space:]]+"([^"]+)".*/\1/p' \
                "${KERNEL_DIR}/include/linux/susfs.h" 2>/dev/null | head -n1)
        export_env SUSFS_VERSION "${sv:-unknown}"
        export_env SUSFS_BRANCH_RESOLVED "$branch"
        ok "SUSFS ${sv:-?} applied from branch ${branch}"
        summary "| SUSFS | \`${sv:-unknown}\` (branch \`${branch}\`) |"
        endgroup
}

susfs_is_bundled() {
        local bundled=${KSU_SUSFS_BUNDLED_REFS:--} ref=${KSU_REF_RESOLVED:-}
        [ "$bundled" = "-" ] && return 1

        local r
        for r in $bundled; do
                [ "$r" = "$ref" ] && return 0
        done

        local ksu_dir="${KERNEL_DIR}/${KSU_DIR:-KernelSU}"
        [ -d "$ksu_dir" ] && grep -rqs 'CONFIG_KSU_SUSFS\|config KSU_SUSFS' "${ksu_dir}/kernel/Kconfig" 2>/dev/null
}

susfs_defconfig() {
        local defconfig=$1
        local ksu_dir="${KERNEL_DIR}/${KSU_DIR:-KernelSU}"

        local syms
        syms=$(grep -rhoE '^[[:space:]]*config[[:space:]]+KSU_SUSFS[A-Z_]*' \
                        "$ksu_dir" "${KERNEL_DIR}/fs/Kconfig" "${KERNEL_DIR}/drivers/kernelsu" 2>/dev/null \
                | awk '{print $2}' | sort -u)

        if [ -z "$syms" ]; then
                die "found no KSU_SUSFS Kconfig symbols to enable."
        fi

        local s enabled=0
        for s in $syms; do
                case "$s" in
                        KSU_SUSFS_SUS_SU | KSU_SUSFS_SUS_OVERLAYFS)
                                kconf_disable "$defconfig" "CONFIG_${s}" ;;
                        *)
                                kconf_enable "$defconfig" "CONFIG_${s}"
                                enabled=$((enabled + 1)) ;;
                esac
        done

        ok "enabled ${enabled} SUSFS options discovered from Kconfig"
        debug "SUSFS symbols: $(printf '%s ' $syms)"
}

# =============================================================== path_umount

path_umount_apply() {
        local ns="${KERNEL_DIR}/fs/namespace.c"
        group "Backporting path_umount()"

        local kver
        kver=$(kernel_version "$KERNEL_DIR") || die "cannot read kernel version"

        if ver_ge "$kver" "5.9"; then
                info "kernel ${kver} already provides path_umount() upstream; nothing to do"
                endgroup
                return 0
        fi

        [ -f "$ns" ] || die "fs/namespace.c not found"

        if grep -q '^int path_umount\|^static int path_umount' "$ns"; then
                info "path_umount() is already present in fs/namespace.c; nothing to do"
                endgroup
                return 0
        fi

        local anchor='Now umount can handle mount points as well as block devices'
        grep -q "$anchor" "$ns" \
                || die "could not find the insertion point in fs/namespace.c; patch this kernel manually"

        local snippet
        snippet=$(mktemp)

        if ! grep -q 'static int can_umount' "$ns"; then
                cat >>"$snippet" <<'EOF'
static int can_umount(const struct path *path, int flags)
{
        struct mount *mnt = real_mount(path->mnt);

        if (flags & ~(MNT_FORCE | MNT_DETACH | MNT_EXPIRE | UMOUNT_NOFOLLOW))
                return -EINVAL;
        if (!may_mount())
                return -EPERM;
        if (path->dentry != path->mnt->mnt_root)
                return -EINVAL;
        if (!check_mnt(mnt))
                return -EINVAL;
        if (mnt->mnt.mnt_flags & MNT_LOCKED)
                return -EINVAL;
        if (flags & MNT_FORCE && !capable(CAP_SYS_ADMIN))
                return -EPERM;
        return 0;
}

EOF
        fi

        cat >>"$snippet" <<'EOF'
int path_umount(struct path *path, int flags)
{
        struct mount *mnt = real_mount(path->mnt);
        int ret;

        ret = can_umount(path, flags);
        if (!ret)
                ret = do_umount(mnt, flags);

        dput(path->dentry);
        mntput_no_expire(mnt);
        return ret;
}

EOF

        local lineno
        lineno=$(grep -n "$anchor" "$ns" | head -n1 | cut -d: -f1)
        local start=$lineno

        while [ "$start" -gt 1 ] && ! sed -n "${start}p" "$ns" | grep -q '/\*'; do
                start=$((start - 1))
        done

        local tmp
        tmp=$(mktemp)

        head -n "$((start - 1))" "$ns" >"$tmp"
        cat "$snippet" >>"$tmp"
        tail -n "+${start}" "$ns" >>"$tmp"

        mv "$tmp" "$ns"
        rm -f "$snippet"

        grep -q '^int path_umount' "$ns" || die "path_umount() insertion failed"
        ok "path_umount() backported into fs/namespace.c (kernel ${kver})"
        summary "| path_umount | backported (kernel ${kver}) |"
        endgroup
}

# ============================================================== extra patches

SUKISU_PATCH_REPO=${SUKISU_PATCH_REPO:-https://github.com/ShirkNeko/SukiSU_patch.git}

sukisu_patch_dir() {
        local dir="${WORKSPACE}/SukiSU_patch"

        if [ ! -d "$dir" ]; then
                retry 3 git clone -q --depth=1 "$SUKISU_PATCH_REPO" "$dir" \
                        || die "failed to clone ${SUKISU_PATCH_REPO}"
        fi

        printf '%s' "$dir"
}

hide_stuff_apply() {
        group "Applying hide_stuff"

        local dir patch
        dir=$(sukisu_patch_dir)
        patch="${dir}/69_hide_stuff.patch"

        [ -f "$patch" ] || {
                warn "69_hide_stuff.patch not found in the patch repo; skipping"
                endgroup
                return 0
        }

        ( cd "$KERNEL_DIR" && apply_patch "$patch" 1 ) || warn "hide_stuff did not apply cleanly; continuing"
        endgroup
}

hooks_patch_apply() {
        local variant=${KSU_VARIANT:-none} kver
        kver=$(kernel_version "$KERNEL_DIR") || return 0

        group "Applying manual syscall hooks (kernel ${kver})"

        if [ "$variant" = "resukisu" ]; then
                local dir="${WORKSPACE}/ReSukiSU_Patches"

                [ -d "$dir" ] || retry 3 git clone -q --depth=1 \
                        https://github.com/ReSukiSU/ReSukiSU_Patches.git "$dir" || true

                local p="${dir}/scope-minimized/kernel-${kver}.patch"

                if [ -f "$p" ]; then
                        ( cd "$KERNEL_DIR" && apply_patch "$p" 1 ) && {
                                endgroup
                                return 0
                        }
                else
                        info "ReSukiSU ships no scope-minimized patch for kernel ${kver}"
                fi
        fi

        if [ "$variant" = "sukisu-ultra" ]; then
                local dir p
                dir=$(sukisu_patch_dir)

                for p in "${dir}/${kver}/"*hook*.patch "${dir}/hooks/syscall_hooks.patch"; do
                        [ -f "$p" ] || continue

                        if ( cd "$KERNEL_DIR" && apply_patch "$p" 1 ); then
                                endgroup
                                return 0
                        fi
                done
        fi

        info "falling back to the bundled legacy hook script"
        ( cd "$KERNEL_DIR" && bash "${REPO_ROOT}/patches/legacy_ksu_hooks.sh" )
        endgroup
}

# ========================================================== SukiSU compatibility

sukisu_414_compat_apply() {
        [ "${KSU_VARIANT:-none}" = "sukisu-ultra" ] || return 0

        local kver ksu_dir
        kver=$(kernel_version "$KERNEL_DIR") || return 0
        [ "$kver" = "4.14" ] || return 0

        ksu_dir="${KERNEL_DIR}/${KSU_DIR:-KernelSU}/kernel"
        [ -d "$ksu_dir" ] || die "SukiSU kernel directory missing: ${ksu_dir}"

        group "Applying SukiSU Linux 4.14 compatibility fixes"

        python3 - "$ksu_dir" "$KERNEL_DIR" <<'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
kernel_root = Path(sys.argv[2])

allowlist = root / "policy" / "allowlist.c"
text = allowlist.read_text()
text = text.replace("        fallthrough;", "        /* fall through */")
allowlist.write_text(text)

ksud = root / "runtime" / "ksud.c"
lines = ksud.read_text().splitlines()
fixed = []

calls = {
    "ksu_selinux_hide_handle_post_fs_data();",
    "ksu_selinux_hide_handle_second_stage();",
}

for line in lines:
    if line.strip() in calls:
        fixed.extend([
            "#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 10, 0)",
            line,
            "#endif",
        ])
    else:
        fixed.append(line)

ksud.write_text("\n".join(fixed) + "\n")

event = root / "sulog" / "event.c"
text = event.read_text()
text = text.replace(
    "#define USER_ARG_NULL user_arg_null_ptr()",
    "#define USER_ARG_NULL (*user_arg_null_ptr())",
)
event.write_text(text)

reboot = kernel_root / "kernel" / "reboot.c"
text = reboot.read_text()

declaration = """#ifdef CONFIG_KSU
extern int ksu_handle_sys_reboot(int magic1, int magic2, unsigned int cmd,
                                 void __user **arg);
#endif
"""

if "extern int ksu_handle_sys_reboot" not in text:
    anchor = "static DEFINE_MUTEX(reboot_mutex);\n"

    if anchor not in text:
        raise SystemExit("SukiSU 4.14: reboot mutex anchor not found")

    text = text.replace(anchor, anchor + "\n" + declaration, 1)

call = "\tksu_handle_sys_reboot(magic1, magic2, cmd, &arg);"

if call not in text:
    syscall = text.find("SYSCALL_DEFINE4(reboot")

    if syscall < 0:
        raise SystemExit("SukiSU 4.14: reboot syscall not found")

    before, body = text[:syscall], text[syscall:]
    anchor = "\tint ret = 0;\n"

    if anchor not in body:
        raise SystemExit("SukiSU 4.14: reboot syscall body anchor not found")

    hook = """
#ifdef CONFIG_KSU
        ksu_handle_sys_reboot(magic1, magic2, cmd, &arg);
#endif
"""

    body = body.replace(anchor, anchor + hook, 1)
    text = before + body

reboot.write_text(text)
PY

        ok "SukiSU Linux 4.14 compatibility fixes applied"
        endgroup
}

# Linux 4.19 does not provide linux/static_call.h.
# Keep the include available only on kernels that provide the API.
sukisu_static_call_compat_apply() {
        [ "${KSU_VARIANT:-none}" = "sukisu-ultra" ] || return 0

        local kver
        kver=$(kernel_version "$KERNEL_DIR") || return 0
        [ "$kver" = "4.19" ] || return 0

        group "Applying SukiSU Linux 4.19 static_call compatibility"

        python3 - "${KERNEL_DIR}" <<'PY'
from pathlib import Path
import re
import sys

root = Path(sys.argv[1])
header = root / "drivers/kernelsu/kernel_includes.h"

if not header.is_file():
    raise SystemExit(
        f"SukiSU 4.19 compatibility: missing {header}"
    )

text = header.read_text()

# Ensure LINUX_VERSION_CODE and KERNEL_VERSION are available.
if not re.search(r'(?m)^[ \t]*#[ \t]*include[ \t]*[<"]linux/version\.h[>"]', text):
    text = '#include <linux/version.h>\n' + text

pattern = re.compile(
    r'(?m)^([ \t]*)#[ \t]*include[ \t]*'
    r'[<"]linux/static_call\.h[>"][ \t]*(?://.*)?$'
)

replacement = (
    r'\1#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 10, 0)\n'
    r'\1# include <linux/static_call.h>\n'
    r'\1#endif'
)

updated, count = pattern.subn(replacement, text)

if count:
    header.write_text(updated)
    print(f"Guarded static_call.h include in {header}")
elif re.search(r'linux/static_call\.h', text):
    print("static_call.h include already guarded; no change")
else:
    raise SystemExit(
        "SukiSU 4.19 compatibility: static_call.h include not found"
    )
PY

        ok "SukiSU Linux 4.19 static_call compatibility applied"
        endgroup
}

# ======================================================================== KPM

kpm_patch_image() {
        local image=$1
        group "Applying KPM (patch_linux)"

        local dir tool
        dir=$(sukisu_patch_dir)
        tool="${dir}/kpm/patch_linux"

        [ -f "$tool" ] || die "kpm/patch_linux not found in ${SUKISU_PATCH_REPO}"

        chmod +x "$tool"

        ( cd "$(dirname "$image")" && "$tool" "$(basename "$image")" ) \
                || die "patch_linux failed"

        local out
        out="$(dirname "$image")/oImage"

        [ -f "$out" ] || die "patch_linux did not produce oImage"

        mv -f "$out" "$image"

        ok "KPM applied to $(basename "$image")"
        summary "| KPM | applied |"
        endgroup
}

# --------------------------------------------------------------------- main

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
        case "${1:-all}" in
                susfs)
                        susfs_apply
                        ;;
                path_umount)
                        path_umount_apply
                        ;;
                hide_stuff)
                        hide_stuff_apply
                        ;;
                hooks)
                        hooks_patch_apply
                        ;;
                kpm)
                        kpm_patch_image "$2"
                        ;;
                all)
                        # Apply Neo3 toolchain compatibility patches first.
                        neo3_local_patches_apply

                        # Order matters: path_umount and hook patches go first.
                        if is_true "${ENABLE_PATH_UMOUNT:-false}"; then
                                path_umount_apply
                        fi

                        if [ "${KSU_VARIANT:-none}" != "none" ] &&
                           [ "${KSU_HOOK_MODE_RESOLVED:-}" = "manual" ]; then
                                hooks_patch_apply
                        fi

                        sukisu_414_compat_apply
                        sukisu_static_call_compat_apply

                        if is_true "${ENABLE_SUSFS:-false}"; then
                                susfs_apply
                        fi

                        if is_true "${ENABLE_HIDE_STUFF:-false}"; then
                                hide_stuff_apply
                        fi
                        ;;
                *)
                        die "unknown patch step '$1'"
                        ;;
        esac
fi