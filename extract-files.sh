#!/bin/bash
#
# 從 LineageOS 抓取 recovery 解密需要的檔案與核心
#
# 用法:
#   ./extract-files.sh                       # 預設 lineage-23.2 + 最新官方 build
#   ./extract-files.sh lineage-24.0          # 換成 LOS 24 的 vendor 檔案
#   ./extract-files.sh lineage-24.0 /path/recovery.img SHA256  # 用指定的 LOS recovery.img 取核心
#
# 會更新:
#   recovery/root/system/bin/   keymaster / gatekeeper / qseecomd
#   recovery/root/vendor/lib64/ 它們需要的 vendor 函式庫
#   prebuilt/                   Image.gz, dtb/davinci.dtb, dtbo.img (全部取自 LOS 官方 recovery.img)
#
set -euo pipefail

BRANCH="${1:-lineage-23.2}"
RECOVERY_IMG="${2:-}"
HERE="$(cd "$(dirname "$0")" && pwd)"
RAW="https://raw.githubusercontent.com/TheMuppets/proprietary_vendor_xiaomi_sm6150-common/$BRANCH/proprietary"

# 解密需要的 vendor 執行檔 (放到 /system/bin，qcom twrp-common 的服務路徑)
BINS=(
    vendor/bin/hw/android.hardware.keymaster@4.1-service-qti
    vendor/bin/hw/android.hardware.gatekeeper@1.0-service-qti
    vendor/bin/qseecomd
)

# 依賴 (由 readelf 遞迴解析 + qseecomd 動態載入的 listener)
LIBS=(
    vendor/lib64/hw/android.hardware.gatekeeper@1.0-impl-qti.so
    vendor/lib64/libGPreqcancel.so
    vendor/lib64/libGPreqcancel_svc.so
    vendor/lib64/libQSEEComAPI.so
    vendor/lib64/libdiag.so
    vendor/lib64/libdrmfs.so
    vendor/lib64/libdrmtime.so
    vendor/lib64/libkeymasterdeviceutils.so
    vendor/lib64/libkeymasterutils.so
    vendor/lib64/libqcbor.so
    vendor/lib64/libqisl.so
    vendor/lib64/libqtikeymaster4.so
    vendor/lib64/librpmb.so
    vendor/lib64/libssd.so
    vendor/lib64/libtime_genoff.so
)

# Work in a temporary directory. No tracked file changes until every input passes.
STAGE="$(mktemp -d)"
trap 'rm -rf -- "$STAGE"' EXIT
ROOT="$STAGE/recovery/root"
[[ "$BRANCH" =~ ^lineage-[0-9]+(\.[0-9]+)?$ ]] || { echo "Invalid branch" >&2; exit 1; }
if [[ -z "$RECOVERY_IMG" ]]; then
    curl -fsSL --retry 3 https://download.lineageos.org/api/v2/devices/davinci/builds -o "$STAGE/builds.json"
    python3 -I - "$STAGE/builds.json" "${BRANCH#lineage-}" > "$STAGE/source" <<'PY'
import json, sys
from urllib.parse import urlparse
with open(sys.argv[1]) as src:
    builds = sorted(json.load(src), key=lambda b: b["datetime"], reverse=True)
for build in builds:
    if build["version"] != sys.argv[2]:
        continue
    for f in build["files"]:
        if f["filename"] == "recovery.img":
            url = urlparse(f["url"])
            if url.scheme != "https" or not url.path.startswith("/full/davinci/"):
                raise SystemExit("Unexpected recovery URL")
            print(f["url"], f["sha256"])
            sys.exit(0)
raise SystemExit("No matching official davinci recovery.img")
PY
    read -r URL EXPECTED < "$STAGE/source"
    RECOVERY_IMG="$STAGE/recovery.img"
    curl -fsSL --retry 3 "$URL" -o "$RECOVERY_IMG"
else
    EXPECTED="${3:?Supply the trusted SHA-256 of the local davinci recovery.img}"
fi
python3 -I - "$RECOVERY_IMG" "$EXPECTED" "$STAGE/prebuilt" <<'PY'
import hashlib, struct, sys
from pathlib import Path

img, expected, out = Path(sys.argv[1]), sys.argv[2].lower(), Path(sys.argv[3])
if not 4096 < img.stat().st_size <= 67108864:
    raise SystemExit("Invalid recovery size")
data = img.read_bytes()
if hashlib.sha256(data).hexdigest() != expected:
    raise SystemExit("Recovery SHA-256 mismatch")
ks, _, rs, _, ss, _, _, page, hv = struct.unpack_from("<9I", data, 8)
size, off, _, ds = struct.unpack_from("<IQII", data, 1632)
if data[:8] != b"ANDROID!" or hv != 2 or page != 4096 or not min(ks, rs, size, ds):
    raise SystemExit("Expected a davinci v2 recovery image")
def align(n):
    return (n + page - 1) // page * page
if off != page + align(ks) + align(rs) + align(ss) or off + align(size) + ds > len(data):
    raise SystemExit("Invalid recovery payload offsets")
kernel = data[page:page+ks]
dtbo = data[off:off+size]
dtb = data[off+align(size):off+align(size)+ds]
if not (kernel.startswith(b"\x1f\x8b") and dtb.startswith(b"\xd0\x0d\xfe\xed")
        and dtbo.startswith(b"\xd7\xb7\xab\x1e") and b"DAVINCI\0" in dtbo):
    raise SystemExit("Unexpected kernel, DTB or davinci DTBO")
(out / "dtb").mkdir(parents=True)
(out / "Image.gz").write_bytes(kernel)
(out / "dtbo.img").write_bytes(dtbo)
(out / "dtb/davinci.dtb").write_bytes(dtb)
PY

fetch() {
    local src="$1" dst="$2"
    mkdir -p "$(dirname "$dst")"
    curl -fsSL --retry 3 "$RAW/$src" -o "$dst"
    [[ "$(head -c 4 "$dst")" == $'\x7fELF' ]] || { echo "Invalid ELF: $src" >&2; exit 1; }
}
for b in "${BINS[@]}"; do
    fetch "$b" "$ROOT/system/bin/$(basename "$b")"
    chmod 0755 "$ROOT/system/bin/$(basename "$b")"
done
for l in "${LIBS[@]}"; do
    fetch "$l" "$ROOT/$l"
done
cp -R "$STAGE/prebuilt" "$STAGE/recovery" "$HERE/"
echo "Review the changes and update ci/prebuilts.sha256 before building."
