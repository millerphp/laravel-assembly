#!/bin/sh
# Concurrency stress test for the threaded server (phase T).
#
#   tests/threads.sh                                  the native build
#   OS=linux ARCH=arm64 RUNNER=qemu-aarch64 tests/threads.sh
#   tests/threads.sh bin/laravel-linux-arm64          a specific binary
#
# 1. reference: every route once on a single-threaded server (THREADS=1)
# 2. burst: thousands of concurrent GETs on a pool (TARGET=4, MAX=16); every
#    body must equal the reference once tokens/counters are masked, and the
#    pool must grow past TARGET
# 3. sessions: concurrent users, each with its own cookie jar — CSRF, failed
#    validation (errors + old input), guestbook posts (flash), login/logout —
#    must never see another user's session data
# 4. shrink: idle burst workers exit back to TARGET, then to MIN
# 5. graceful shutdown: SIGTERM with requests in flight — every response
#    that arrives is complete and correct, the server exits 0
# 6. benchmark: requests/s with 1 thread vs the pool (BENCH=0 skips it)
#
# Sizes: REQS (burst requests, default 2000), USERS (session users, 40),
# CONC (client concurrency, 32), BENCH_REQS (800).
ulimit -c 0
cd "$(dirname "$0")/.." || exit 1

BIN=${1:-$(make -s bin-path)}
[ -x "$BIN" ] || { echo "no binary at $BIN (run make first)"; exit 1; }
command -v python3 >/dev/null || { echo "python3 is required"; exit 1; }
PORT=${PORT:-19$(( $$ % 900 + 100 ))}

exec python3 -I - "$BIN" "$PORT" <<'PY'
import os, re, sys, time, signal, subprocess, threading, random, http.client, urllib.parse
from concurrent.futures import ThreadPoolExecutor

BIN, PORT = sys.argv[1], int(sys.argv[2])
RUNNER = os.environ.get("RUNNER", "").split()
REQS = int(os.environ.get("REQS", "2000"))
USERS = int(os.environ.get("USERS", "40"))
CONC = int(os.environ.get("CONC", "32"))
BENCH = os.environ.get("BENCH", "1") != "0"
BENCH_REQS = int(os.environ.get("BENCH_REQS", "800"))

passed = failed = 0
def ok(msg):
    global passed; passed += 1; print("  \033[32m✓\033[0m " + msg, flush=True)
def bad(msg, why=""):
    global failed; failed += 1
    print("  \033[31m✗\033[0m " + msg + ("\n      " + why if why else ""), flush=True)
def check(cond, msg, why=""):
    ok(msg) if cond else bad(msg, why)

class Server:
    def __init__(self, port, **env):
        self.port = port
        self.log = open(f"/tmp/threads-test-{os.getpid()}-{port}.log", "w+")
        e = dict(os.environ); e.update({k: str(v) for k, v in env.items()}); e["APP_PORT"] = str(port)
        for k in ("THREADS", "MIN_THREADS", "TARGET_THREADS", "MAX_THREADS", "THREAD_IDLE_TIMEOUT", "THREAD_DEBUG"):
            if k not in env: e.pop(k, None)
        self.p = subprocess.Popen(RUNNER + [BIN, "serve"], stdout=self.log, stderr=subprocess.STDOUT, env=e)
        for _ in range(100):
            try:
                if request(port, "GET", "/api/status")[0] == 200: return
            except OSError: pass
            time.sleep(0.1)
        raise SystemExit("server did not start:\n" + self.text())
    def text(self):
        self.log.flush(); self.log.seek(0); return self.log.read()
    def stop(self, sig=signal.SIGTERM, timeout=30):
        if self.p.poll() is None: self.p.send_signal(sig)
        try: return self.p.wait(timeout)
        except subprocess.TimeoutExpired:
            self.p.kill(); self.p.wait(); return None
    def close(self):
        if self.p.poll() is None: self.p.kill(); self.p.wait()
        self.log.close(); os.unlink(self.log.name)

def request(port, method, path, body=None, cookie=None, timeout=60):
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    h = {}
    if cookie: h["Cookie"] = "laravel_session=" + cookie
    if body is not None:
        body = urllib.parse.urlencode(body); h["Content-Type"] = "application/x-www-form-urlencoded"
    c.request(method, path, body=body, headers=h)
    r = c.getresponse()
    data = r.read().decode("utf-8", "replace")
    hdr = {k.lower(): v for k, v in r.getheaders()}
    c.close()
    return r.status, hdr, data

MASKS = [
    (re.compile(r'name="_token" value="[A-Za-z0-9]{40}"'), 'name="_token" value="TOKEN"'),
    (re.compile(r'(<meta name="csrf-token" content=")[A-Za-z0-9]{40}'), r'\1TOKEN'),
    (re.compile(r'request <strong>#\d+</strong>'), 'request <strong>#N</strong>'),
    (re.compile(r'(Uptime: <strong>)\d+'), r'\1N'),
    (re.compile(r'(Requests served: <strong>)\d+'), r'\1N'),
    (re.compile(r'"requests":\d+,"uptime_seconds":\d+'), '"requests":N,"uptime_seconds":N'),
]
def norm(body):
    for rx, rep in MASKS: body = rx.sub(rep, body)
    return body

ROUTES = ["/", "/about", "/hello/Ada", "/hello/%3Cb%3E", "/posts", "/posts/zero-allocations",
          "/posts/hello-world", "/posts/blade-without-php", "/guestbook", "/login", "/blade",
          "/docs", "/docs/installation", "/docs/blade", "/docs/models", "/api/posts",
          "/api/status", "/nope", "/posts/missing"]
TOKEN = re.compile(r'name="_token" value="([A-Za-z0-9]{40})"')
def cookie_of(hdr, old):
    m = re.search(r"laravel_session=([A-Za-z0-9]{40})", hdr.get("set-cookie", ""))
    return m.group(1) if m else old

print(f"Thread-testing {BIN} on :{PORT} (REQS={REQS} USERS={USERS} CONC={CONC})", flush=True)

# --- 1. reference ------------------------------------------------------------
s = Server(PORT, THREADS=1)
ref = {}
try:
    for r in ROUTES:
        st, hdr, body = request(PORT, "GET", r)
        ref[r] = (st, norm(body))
finally:
    s.stop(); s.close()
check(all(v[0] in (200, 302, 404) for v in ref.values()), "reference run (THREADS=1)", str({k: v[0] for k, v in ref.items()}))

# --- 2. burst ------------------------------------------------------------------
s = Server(PORT, MIN_THREADS=2, TARGET_THREADS=4, MAX_THREADS=16, THREAD_IDLE_TIMEOUT="500ms", THREAD_DEBUG=1)
try:
    banner = s.text()
    check("Threads: min=2 target=4 max=16 idle=500ms" in banner, "banner shows the thread config")
    mism = []; errs = []
    def one(i):
        r = ROUTES[i % len(ROUTES)]
        try:
            st, hdr, body = request(PORT, "GET", r)
        except Exception as e:
            errs.append(f"{r}: {e!r}"); return
        if (st, norm(body)) != ref[r]: mism.append((r, st, body))
    t0 = time.time()
    with ThreadPoolExecutor(CONC) as ex: list(ex.map(one, range(REQS)))
    dt = time.time() - t0
    check(not errs, f"{REQS} concurrent GETs answered ({REQS/dt:.0f} req/s)", "; ".join(errs[:3]))
    check(not mism, "every body equals the single-threaded one",
          f"{len(mism)} differ, first: {mism[0][0]} status {mism[0][1]}" if mism else "")
    log = s.text()
    starts = [int(x) for x in re.findall(r"threads: start #\d+ live=(\d+)", log)]
    check(max(starts or [0]) > 4, f"the pool grew past TARGET under load (peak live={max(starts or [0])})")
    check(max(starts or [0]) <= 16, "and never past MAX")

    # --- 3. sessions -----------------------------------------------------------
    problems = []
    def user(u):
        try:
            name = f"user{u}x{random.randrange(10**6)}"
            st, hdr, body = request(PORT, "GET", "/guestbook")
            jar = cookie_of(hdr, None); tok = TOKEN.search(body).group(1)
            # CSRF: another session's token or none is refused
            st, _, _ = request(PORT, "POST", "/guestbook", {"name": name, "message": "x"}, jar and None)
            if st != 419: problems.append(f"{u}: no-session POST gave {st}")
            st, _, _ = request(PORT, "POST", "/guestbook", {"_token": "A" * 40, "name": name, "message": "x"}, jar)
            if st != 419: problems.append(f"{u}: wrong-token POST gave {st}")
            # failed validation: errors + old input, for this user only
            st, hdr, _ = request(PORT, "POST", "/guestbook", {"_token": tok, "name": name, "message": ""}, jar)
            if st != 303: problems.append(f"{u}: invalid POST gave {st}")
            st, hdr, body = request(PORT, "GET", "/guestbook", None, jar)
            if f'value="{name}"' not in body: problems.append(f"{u}: old input missing")
            if "The message field is required." not in body: problems.append(f"{u}: error missing")
            for other in re.findall(r'value="(user\d+x\d+)"', body):
                if other != name: problems.append(f"{u}: sees {other}'s old input")
            # valid post: flash for this user
            st, hdr, _ = request(PORT, "POST", "/guestbook", {"_token": tok, "name": name, "message": f"hello from {name}"}, jar)
            if st != 303: problems.append(f"{u}: valid POST gave {st}")
            st, hdr, body = request(PORT, "GET", "/guestbook", None, jar)
            if "Thanks for signing the guestbook!" not in body: problems.append(f"{u}: flash missing")
            if f"hello from {name}" not in body: problems.append(f"{u}: own entry missing")
            st, hdr, body = request(PORT, "GET", "/guestbook", None, jar)
            if "Thanks for signing the guestbook!" in body: problems.append(f"{u}: flash shown twice")
            # login / logout
            st, hdr, body = request(PORT, "GET", "/login", None, jar)
            tok = TOKEN.search(body).group(1)
            st, hdr, _ = request(PORT, "POST", "/login", {"_token": tok, "email": "demo@example.com", "password": "password"}, jar)
            nj = cookie_of(hdr, jar)
            if st != 303 or nj == jar: problems.append(f"{u}: login gave {st}, id {'kept' if nj == jar else 'new'}")
            jar = nj
            st, hdr, body = request(PORT, "GET", "/", None, jar)
            if 'href="/login"' in body: problems.append(f"{u}: not signed in after login")
            st, hdr, body = request(PORT, "GET", "/login", None, jar)
            if st != 302: problems.append(f"{u}: /login when signed in gave {st}")
            st, hdr, body = request(PORT, "GET", "/guestbook", None, jar)
            tok = TOKEN.search(body).group(1)
            st, hdr, _ = request(PORT, "POST", "/logout", {"_token": tok}, jar)
            jar = cookie_of(hdr, jar)
            if st != 303: problems.append(f"{u}: logout gave {st}")
            st, hdr, body = request(PORT, "GET", "/", None, jar)
            if 'href="/login"' not in body: problems.append(f"{u}: still signed in after logout")
        except Exception as e:
            problems.append(f"{u}: {e!r}")
    noise_stop = threading.Event(); noise_bad = []
    def noise():
        i = 0
        while not noise_stop.is_set():
            r = ROUTES[i % len(ROUTES)]; i += 1
            if r == "/guestbook": continue     # its rows change while users post
            st, hdr, body = request(PORT, "GET", r)
            if (st, norm(body)) != ref[r]: noise_bad.append(r)
    ns = [threading.Thread(target=noise) for _ in range(4)]
    for t in ns: t.start()
    with ThreadPoolExecutor(min(USERS, CONC)) as ex: list(ex.map(user, range(USERS)))
    noise_stop.set()
    for t in ns: t.join()
    check(not problems, f"{USERS} concurrent users: CSRF, validation, flash, login/logout isolated", "; ".join(problems[:4]))
    check(not noise_bad, "background GETs stayed correct meanwhile", str(noise_bad[:3]))
    st, hdr, body = request(PORT, "GET", "/guestbook")
    n = len(re.findall(r"hello from user\d+x\d+", body))
    check(n == min(USERS, 50), f"guestbook holds every post ({n})")

    # --- 4. shrink -------------------------------------------------------------
    def live():
        log = s.text()
        return len(re.findall(r"threads: start #", log)) - len(re.findall(r"threads: exit #", log))
    deadline = time.time() + 20
    while time.time() < deadline and live() > 4: time.sleep(0.25)
    check(live() == 4, f"idle burst workers exit back to TARGET (live={live()})")
    deadline = time.time() + 40
    while time.time() < deadline and live() > 2: time.sleep(0.5)
    check(live() == 2, f"after 10x the idle timeout the pool shrinks to MIN (live={live()})")
    check(request(PORT, "GET", "/")[0] == 200, "still serving at MIN")

    # --- 5. graceful shutdown --------------------------------------------------
    results = []
    def inflight(i):
        try:
            st, hdr, body = request(PORT, "GET", "/blade")
            results.append((st, norm(body) == ref["/blade"][1]))
        except Exception as e:
            results.append(("err", repr(e)))
    ts = [threading.Thread(target=inflight, args=(i,)) for i in range(48)]
    for t in ts: t.start()
    time.sleep(0.15)
    code = s.stop(signal.SIGTERM, 60)
    for t in ts: t.join()
    done = [r for r in results if r[0] == 200]
    broken = [r for r in results if r[0] not in (200, "err") or (r[0] == 200 and not r[1])]
    check(code == 0, f"SIGTERM: the server exits 0 (got {code})")
    check(done and not broken, f"in-flight requests finished intact ({len(done)} of {len(results)} served, rest refused)", str(broken[:3]))
    check("threads: stopped" in s.text(), "every worker reaped before exit")
finally:
    s.close()

# --- 6. benchmark --------------------------------------------------------------
if BENCH:
    import shutil
    AB = shutil.which("ab")
    def bench(path, **env):
        sv = Server(PORT, **env)
        try:
            url = f"http://127.0.0.1:{PORT}{path}"
            if AB:      # ApacheBench, when installed, outruns a Python client
                subprocess.run([AB, "-q", "-n", "200", "-c", "32", url], capture_output=True)
                out = subprocess.run([AB, "-q", "-n", str(BENCH_REQS * 4), "-c", "32", url],
                                     capture_output=True, text=True).stdout
                m = re.search(r"Requests per second:\s+([\d.]+)", out)
                return float(m.group(1)) if m else 0.0
            def one(i): request(PORT, "GET", path)
            with ThreadPoolExecutor(16) as ex: list(ex.map(one, range(50)))       # warm-up
            t0 = time.time()
            with ThreadPoolExecutor(16) as ex: list(ex.map(one, range(BENCH_REQS)))
            return BENCH_REQS / (time.time() - t0)
        finally:
            sv.stop(); sv.close()
    ncpu = len(os.sched_getaffinity(0))
    for path in ("/", "/blade"):
        r1 = bench(path, THREADS=1)
        rn = bench(path)
        print(f"  benchmark GET {path} ({'ab' if AB else 'python'} client): 1 thread {r1:.0f} req/s, "
              f"default pool (TARGET={ncpu}) {rn:.0f} req/s ({rn/max(r1, 1):.1f}x)", flush=True)

print(f"\n  {passed} passed, {failed} failed")
sys.exit(1 if failed else 0)
PY
