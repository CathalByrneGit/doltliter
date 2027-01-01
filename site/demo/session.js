// One R session in a guest. Shared by the page's worker and the build's check
// (tools/demo/check.mjs), which pass in the SDK and a way to read disk pieces.
const PREFIX = "/opt/doltliter-demo";
const MOUNT = [
  "mkdir -p /r",
  "mount -t ext4 -o ro /dev/wda /r",
  "mount -t proc proc /r/proc",
  "mount -t tmpfs tmpfs /r/tmp",
  "mount --bind /dev /r/dev",
  "mount --bind /bin /r/bin",
].join(" && ");
const ENV = [
  `R_HOME=${PREFIX}/lib/R`,
  `LD_LIBRARY_PATH=/lib:${PREFIX}/lib/R/lib`,
  "PATH=/bin", "HOME=/tmp", "TMPDIR=/tmp", "LANG=C.UTF-8", "TZ=UTC",
  "R_DEFAULT_PACKAGES=methods,utils,stats",
];

// A read-only disk over the gzipped pieces that pack.py wrote.
export function pieceDisk(manifest, load) {
  const { size, chunk, chunks } = manifest;
  const cache = new Map();
  const touched = [];
  const piece = (i) => {
    if (!chunks[i]) return null;
    if (!cache.has(i)) {
      touched.push(i);
      const p = load(chunks[i]);
      cache.set(i, p);
      p.then((b) => cache.set(i, b), () => cache.delete(i));
    }
    return cache.get(i);
  };
  return {
    size, readOnly: true, touched, piece,
    async read(off, views) {
      for (const v of views) {
        for (let at = 0; at < v.length;) {
          const i = Math.floor(off / chunk), from = off % chunk;
          const n = Math.min(v.length - at, chunk - from);
          const b = await piece(i);
          if (b) v.set(b.subarray(from, from + n), at);
          else v.fill(0, at, at + n);
          at += n; off += n;
        }
      }
    },
    write() { throw new Error("read-only disk"); },
  };
}

export async function startSession({ createKernel, kernelOptions = {}, disk, onOutput }) {
  const vm = await createKernel({ disks: [disk], memoryMiB: 512, ...kernelOptions });
  const m = await vm.exec("sh", ["-c", MOUNT]);
  if (m.exitCode) throw new Error(`could not mount the R disk: ${m.stderr}`);
  const r = await vm.spawn("chroot",
    ["/r", "env", "-i", ...ENV, `${PREFIX}/lib/R/bin/exec/R`, "--no-echo", "--no-restore", "--no-save", "--file=/repl.R"],
    { pty: false });

  let waiter = null, tail = "", log = "", ended = false;
  const settle = (fn, v) => { const w = waiter; waiter = null; w?.[fn](v); };
  const nextStatus = () => new Promise((resolve, reject) => {
    if (ended) reject(new Error("R has stopped")); else waiter = { resolve, reject };
  });
  const ready = nextStatus();

  const pump = async (stream, take) => {
    const d = new TextDecoder(), rd = stream.getReader();
    for (;;) {
      const { value, done } = await rd.read();
      if (done) break;
      take(d.decode(value, { stream: true }));
    }
  };
  const out = pump(r.stdout, (s) => {
    tail += s;
    for (;;) {
      const at = tail.indexOf("\x1e");
      if (at < 0) { onOutput(tail); tail = ""; return; }
      const nl = tail.indexOf("\n", at);
      if (at > 0) { onOutput(tail.slice(0, at)); tail = tail.slice(at); continue; }
      if (nl < 0) return;
      const status = tail.slice(1, nl);
      tail = tail.slice(nl + 1);
      settle("resolve", status);
    }
  });
  const err = pump(r.stderr, (s) => { log += s; onOutput(s); });
  Promise.allSettled([out, err]).then(() => {
    ended = true;
    settle("reject", new Error(log.trim().slice(-400) || "the session ended"));
  });

  await ready;
  const stdin = r.stdin.getWriter(), enc = new TextEncoder();
  return {
    vm,
    async run(code) {
      const done = nextStatus();
      done.catch(() => {});
      await stdin.write(enc.encode(code.replaceAll("\x04", "").replace(/\r\n?/g, "\n") + "\n\x04\n"));
      return done;
    },
  };
}
