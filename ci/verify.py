"""Check the davinci v2 recovery payload without executing anything from it."""
import hashlib
import lzma
import shutil
import struct
import sys
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def check(ok, detail):
    if not ok:
        raise ValueError(detail)


def ramdisk_entries(data):
    pos = 0
    files = {}
    while data[pos:pos + 6] == b"070701":
        fields = [int(data[pos+i:pos+i+8], 16) for i in range(6, 110, 8)]
        length, namesize = fields[6], fields[11]
        name = data[pos + 110:pos + 109 + namesize].decode()
        pos = (pos + 110 + namesize + 3) & ~3
        if name == "TRAILER!!!":
            return files
        files[name] = data[pos:pos + length]
        pos = (pos + length + 3) & ~3
    raise ValueError("invalid newc archive")


def verify(path):
    img = path.read_bytes()
    check(0 < len(img) <= 67108864 and img[:8] == b"ANDROID!", "bad image size or magic")
    ks, _, rs, _, ss, _, _, page, version = struct.unpack_from("<9I", img, 8)
    size, off, _, ds = struct.unpack_from("<IQII", img, 1632)
    check(version == 2 and page == 4096, "unexpected boot header")
    check(b"androidboot.super_partition=system" in img[:page], "missing retrofit parameter")

    def align(n):
        return (n + page - 1) // page * page

    start = page + align(ks)
    check(off == start + align(rs) + align(ss), "invalid DTBO offset")
    payload = {
        "prebuilt/Image.gz": img[page:page+ks],
        "prebuilt/dtbo.img": img[off:off+size],
        "prebuilt/dtb/davinci.dtb": img[off+align(size):off+align(size)+ds],
    }
    files = ramdisk_entries(lzma.decompress(img[start:start+rs], format=lzma.FORMAT_ALONE))
    payload.update({"recovery/root/" + k: v for k, v in files.items()})
    for line in (ROOT / "ci/prebuilts.sha256").read_text().splitlines():
        digest, name = line.split()
        check(hashlib.sha256(payload[name]).hexdigest() == digest, name)
    for name in ("system/etc/twrp.flags", "system/etc/recovery.fstab"):
        check(files[name] == (ROOT / "recovery/root" / name).read_bytes(), name)
    check(b"ro.build.ab_update=false" in files["prop.default"].splitlines(), "A/B mismatch")
    for name in ("recovery", "dmctl", "fastbootd"):
        check(files.get("system/bin/" + name), name)
    print(f"Verified {path.name}, {len(img)} bytes, LZMA ramdisk {rs} bytes")


if __name__ == "__main__":
    product, dest = map(Path, sys.argv[1:])
    images = list(product.glob("OrangeFox*-davinci.img")) or [product / "recovery.img"]
    check(len(images) == 1, "ambiguous recovery images")
    image = images[0]
    verify(image)
    for archive in product.glob("OrangeFox*-davinci.zip"):
        with zipfile.ZipFile(archive) as z:
            check(z.testzip() is None, "invalid installer zip")
            check(any(z.read(n) == image.read_bytes() for n in z.namelist()
                      if n.endswith(".img")), "installer image mismatch")
        shutil.copy2(archive, dest)
    shutil.copy2(image, dest)
