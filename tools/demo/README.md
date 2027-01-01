# The browser demo

Builds the files behind [demo.html](https://cathalbyrnegit.github.io/doltliter/demo.html).
The page itself is `site/demo.Rmd` and `site/demo/`.

```sh
MICROMAMBA=/path/to/micromamba tools/demo/build-disk.sh
```

This writes `site/demo/disk` and `site/demo/unkernel`, which are not committed.
The site workflow runs it on every build. It needs write access to `/opt`.

| File | Role |
|---|---|
| `build-disk.sh` | the whole build |
| `conda-linux-aarch64.lock` | the exact R and library builds on the disk |
| `unkernel-version.txt` | the unkernel version, from npm |
| `guest-install.sh` | compiles doltliter, inside unkernel |
| `slim.py`, `pack.py` | keep only the files R needs; cut the disk into pieces |
| `repl.R` | the R session the page talks to |
| `check.mjs` | runs the R blocks of `site/demo.Rmd`; fails if one errors |

Write examples in `site/demo.Rmd` as plain `r` blocks. They share one session,
in order.

To update R or a package, solve again and replace the lock file:

```sh
CONDA_OVERRIDE_GLIBC=2.39 CONDA_OVERRIDE_LINUX=6.12 micromamba create -y -p /tmp/solve \
  --platform linux-aarch64 -c conda-forge 'r-base=4.5' r-dbi r-bit64 'libblas=*=*netlib'
micromamba env export --explicit -p /tmp/solve | grep -v '^#' > tools/demo/conda-linux-aarch64.lock
```
