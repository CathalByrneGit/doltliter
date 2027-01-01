"""Cut an image into gzipped pieces. Pieces that are all zero are not stored;
the manifest marks them. File names are content hashes, so a rebuild changes
only the pieces whose content changed."""
import gzip, hashlib, json, shutil, sys
from pathlib import Path

CHUNK = 1 << 20
image, out = Path(sys.argv[1]), Path(sys.argv[2])
shutil.rmtree(out, ignore_errors=True)
out.mkdir(parents=True)
chunks, total = [], 0
with open(image, "rb") as f:
    while b := f.read(CHUNK):
        if not any(b):
            chunks.append(None)
            continue
        name = hashlib.sha256(b).hexdigest()[:16]
        z = gzip.compress(b, 9, mtime=0)
        (out / f"{name}.bin").write_bytes(z)
        chunks.append(name)
        total += len(z)
(out / "manifest.json").write_text(json.dumps({"size": image.stat().st_size, "chunk": CHUNK, "chunks": chunks}))
print(f"{len(chunks)} pieces, {total / 1e6:.1f} MB gzipped")
