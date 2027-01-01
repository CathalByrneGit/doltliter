"""Copy only what the demo needs out of the full R install: R's base packages,
DBI, bit, bit64, doltliter, and the shared libraries they link to."""
import os, re, shutil, subprocess, sys, tarfile
from pathlib import Path

prefix, pkg_tar, root = Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3])
shutil.rmtree(root, ignore_errors=True)
dest = root / prefix.relative_to("/")
rhome = Path("lib/R")
PACKAGES = ["base", "compiler", "datasets", "graphics", "grDevices", "methods",
            "stats", "tools", "utils", "DBI", "bit", "bit64"]
DROP = {"help", "html", "doc", "demo", "tests", "testme", "po", "translations", "include", "afm", "misc"}

for d in ["bin/exec", "etc", "lib", "modules"]:
    shutil.copytree(prefix / rhome / d, dest / rhome / d, symlinks=True)
for p in PACKAGES:
    shutil.copytree(prefix / rhome / "library" / p, dest / rhome / "library" / p, symlinks=True,
                    ignore=lambda d, names: DROP & set(names))
with tarfile.open(pkg_tar) as t:
    t.extractall(dest / rhome / "library", filter="data")
for d in ["help", "html", "doc", "rstudio"]:
    shutil.rmtree(dest / rhome / "library/doltliter" / d, ignore_errors=True)
(dest / "share").mkdir(parents=True)
shutil.copytree(prefix / "share/zoneinfo", dest / "share/zoneinfo", symlinks=True) if (prefix / "share/zoneinfo").exists() else None
# X11, PNG and internet modules need libraries the demo leaves out.
for m in ["R_X11.so", "R_de.so", "internet.so"]:
    (dest / rhome / "modules" / m).unlink(missing_ok=True)
(dest / rhome / "library/grDevices/libs/cairo.so").unlink(missing_ok=True)

sysroot = prefix / "aarch64-conda-linux-gnu/sysroot"
search = [prefix / "lib", prefix / rhome / "lib", sysroot / "lib64", sysroot / "usr/lib64", sysroot / "lib"]
seen, queue = set(), []

def needed(f):
    o = subprocess.run(["readelf", "-d", f], capture_output=True, text=True).stdout
    return re.findall(r"\(NEEDED\).*\[(.+?)\]", o)

for f in dest.rglob("*"):
    if f.is_file() and not f.is_symlink() and open(f, "rb").read(4) == b"\x7fELF":
        queue += needed(f)
queue += ["ld-linux-aarch64.so.1"]
libdir = root / "lib"
libdir.mkdir(parents=True, exist_ok=True)
while queue:
    n = queue.pop()
    if n in seen or (dest / rhome / "lib" / n).exists():
        continue
    seen.add(n)
    src = next((d / n for d in search if (d / n).exists()), None)
    if src is None:
        sys.exit(f"missing shared library: {n}")
    shutil.copyfile(os.path.realpath(src), libdir / n)
    os.chmod(libdir / n, 0o755)
    queue += needed(libdir / n)

for d in ["proc", "dev", "tmp", "root", "bin", "etc"]:
    (root / d).mkdir(exist_ok=True)
# R calls out to /usr/bin/which and uname; the page mounts busybox over /bin.
(root / "usr").mkdir()
(root / "usr/bin").symlink_to("../bin")
shutil.copytree(sysroot / "lib64/locale/C.utf8", root / "usr/lib/locale/C.utf8")
shutil.copyfile(Path(__file__).with_name("repl.R"), root / "repl.R")
(root / "etc/passwd").write_text("root:x:0:0:root:/root:/bin/sh\n")
# mke2fs lays files out in directory order. Building the final tree on tmpfs in
# sorted order, with one timestamp, makes the same input give the same image.
def place(src, dst):
    if src.is_symlink():
        dst.symlink_to(os.readlink(src))
    elif src.is_dir():
        dst.mkdir()
        for c in sorted(src.iterdir()):
            place(c, dst / c.name)
        os.chmod(dst, 0o755)
    else:
        shutil.copyfile(src, dst)
        os.chmod(dst, 0o755 if os.access(src, os.X_OK) and src.stat().st_mode & 0o100 else 0o644)
    os.utime(dst, (1767225600, 1767225600), follow_symlinks=False)

final = Path(sys.argv[4])
shutil.rmtree(final, ignore_errors=True)
place(root, final)
print(f"{len(seen)} libraries:", " ".join(sorted(seen)))
