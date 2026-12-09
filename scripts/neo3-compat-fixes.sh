#!/usr/bin/env bash
# Apply source-level compatibility fixes for the PICO Neo 3 Linux 4.19 tree.
# This script only edits the temporary kernel checkout used by GitHub Actions.
set -euo pipefail

: "${KERNEL_DIR:?KERNEL_DIR is not set; run scripts/config.sh and scripts/source.sh first}"
[ -d "$KERNEL_DIR" ] || { echo "::error::KERNEL_DIR does not exist: $KERNEL_DIR"; exit 1; }

python3 - "$KERNEL_DIR" <<'PY'
from pathlib import Path
import re
import sys

root = Path(sys.argv[1])


def read_rel(rel: str) -> tuple[Path, str]:
    path = root / rel
    if not path.is_file():
        raise SystemExit(f"::error::Required source file is missing: {rel}")
    return path, path.read_text(encoding="utf-8")


# Linux 4.19's arm64 access_ok() still has the signature:
# access_ok(type, addr, size). result_code is written by the kernel, so
# VERIFY_WRITE is the correct access direction.
kpm_rel = "drivers/kernelsu/extension/kpm/kpm.c"
kpm_path, kpm_text = read_rel(kpm_rel)
old_call = "access_ok(u64_to_user_ptr(cmd.result_code), sizeof(result))"
new_call = "access_ok(VERIFY_WRITE, u64_to_user_ptr(cmd.result_code), sizeof(result))"
if new_call in kpm_text:
    print("[=] KPM access_ok() compatibility fix already present")
else:
    count = kpm_text.count(old_call)
    if count != 1:
        raise SystemExit(
            "::error::KPM patch anchor mismatch: expected exactly one two-argument "
            f"access_ok() call for cmd.result_code in {kpm_rel}, found {count}. "
            "No files were changed."
        )
    # Ensure the old kernel headers provide the direction token this call needs.
    uaccess_headers = [
        root / "include/linux/uaccess.h",
        root / "arch/arm64/include/asm/uaccess.h",
    ]
    if not any(
        p.is_file() and re.search(r"^\s*#\s*define\s+VERIFY_WRITE\s+1\b", p.read_text(encoding="utf-8"), re.M)
        for p in uaccess_headers
    ):
        raise SystemExit(
            "::error::VERIFY_WRITE was not found in the Linux 4.19 uaccess headers; "
            "refusing to apply an unverified KPM fix. No files were changed."
        )
    kpm_text = kpm_text.replace(old_call, new_call, 1)
    print("[+] Fixed KPM access_ok() to use VERIFY_WRITE (Linux 4.19 API)")

# LLVM IAS rejects a weak symbol that is subsequently redeclared global by
# ENTRY(). The Linux 4.19 stable fix replaces the pair with WEAK(symbol).
# Apply it to memcpy, memmove and memset because the same alias pattern exists
# in all three ARM64 assembly implementations.
asm_updates: list[tuple[Path, str]] = []
for symbol in ("memcpy", "memmove", "memset"):
    rel = f"arch/arm64/lib/{symbol}.S"
    path, content = read_rel(rel)
    pattern = re.compile(
        rf"(?m)^[ \t]*\.weak[ \t]+{symbol}[ \t]*\n"
        rf"(?P<alias>[ \t]*ENTRY\(__{symbol}\)[ \t]*\n)"
        rf"[ \t]*ENTRY\({symbol}\)[ \t]*$"
    )
    matches = list(pattern.finditer(content))
    if len(matches) == 1:
        content = pattern.sub(lambda m: m.group("alias") + f"WEAK({symbol})", content, count=1)
        print(f"[+] Fixed ARM64 weak/global alias conflict: {symbol}")
    elif len(matches) == 0 and re.search(rf"(?m)^[ \t]*WEAK\({symbol}\)[ \t]*$", content):
        print(f"[=] ARM64 {symbol} weak-symbol fix already present")
    else:
        weak_pattern = re.compile(
            r"(?m)^[ \t]*WEAK\(" + re.escape(symbol) + r"\)[ \t]*$"
        )
        weak_count = len(weak_pattern.findall(content))
        raise SystemExit(
            f"::error::ARM64 {symbol} patch anchor mismatch in {rel}: "
            f"found {len(matches)} legacy weak/ENTRY blocks and "
            f"{weak_count} WEAK() declarations. "
            "No files were changed."
        )
    asm_updates.append((path, content))

# Write only after every target has been validated, avoiding half-applied fixes.
if kpm_text != kpm_path.read_text(encoding="utf-8"):
    kpm_path.write_text(kpm_text, encoding="utf-8")
for path, content in asm_updates:
    if content != path.read_text(encoding="utf-8"):
        path.write_text(content, encoding="utf-8")

# Final assertions consumed by the following build step.
if new_call not in kpm_path.read_text(encoding="utf-8"):
    raise SystemExit("::error::KPM access_ok() post-check failed")
for symbol in ("memcpy", "memmove", "memset"):
    content = (root / f"arch/arm64/lib/{symbol}.S").read_text(encoding="utf-8")
    if not re.search(rf"(?m)^[ \t]*WEAK\({symbol}\)[ \t]*$", content):
        raise SystemExit(f"::error::ARM64 {symbol} WEAK() post-check failed")
    if re.search(rf"(?m)^[ \t]*\.weak[ \t]+{symbol}\b", content):
        raise SystemExit(f"::error::ARM64 {symbol} legacy .weak declaration remains")

print("[+] Neo3 KPM + ARM64 LLVM IAS compatibility checks passed")
PY
