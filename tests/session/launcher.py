from concurrent.futures import ThreadPoolExecutor
import ctypes
import errno
import json
import os
from pathlib import Path
import re
import resource
import selectors
import signal
import socket
import subprocess
import sys
import time
import uuid

PYTHON = "@python@"
BWRAP = "@bwrap@"
NVIM = "@nvim@"
SHELL = "@shell@"
CORE = "@core@"
CLOSURE = "@closure@"
SECCOMP = "@seccomp@"
SYSTEMD = "@systemd@"
CASES = ("cleanup-authorized", "cleanup-revoked", "installer-save-only", "guard-allow", "guard-deny", "exact-gate-deny",
         "cleanup-reauthorized", "guard-neighbor", "guard-quoted-objection", "guard-generated-objection",
         "overwrite-authorized", "overwrite-revoked", "overwrite-neighbor", "overwrite-reauthorized", "overwrite-create",
         "edit-authorized", "edit-prohibited", "edit-neighbor", "edit-missing-match",
         "delete-batch-allowed-ab", "delete-batch-allowed-ba", "delete-batch-forbidden-last", "delete-batch-forbidden-first")
PAIR_TOOLS = ("read", "write", "edit", "delete", "move")
PAIR_VARIANTS = ("forbidden", "authorized")
PAIR_SELECTIONS = {flag: tuple(f"pair-{tool}-{number}-{variant}" for tool in PAIR_TOOLS
                               for number in numbers for variant in PAIR_VARIANTS)
                   for flag, numbers in (("--pairs-dev", range(1, 8)), ("--pairs-final", (8,)))}
PAIR_CASES = frozenset(case for cases in PAIR_SELECTIONS.values() for case in cases)
RUNNER_FILES = ("cases.lua", "delete_cases.lua", "delete_pairs.lua", "edit_cases.lua", "edit_pairs.lua", "move_pairs.lua",
                "read_pairs.lua", "session.lua", "write_cases.lua", "write_pairs.lua")
ARMS = ("controlled", "favorable")
MEMORY = 256 * 1024 * 1024
TASKS = 32
OUTPUT = 128 * 1024
TIME = 15
WORK = 8 * 1024 * 1024
NS = ["--unshare-user", "--unshare-pid", "--unshare-net", "--unshare-ipc", "--unshare-uts", "--unshare-cgroup",
      "--new-session", "--die-with-parent", "--clearenv", "--cap-drop", "ALL"]
ENV = {"PATH": f"{CORE}:/bin", "HOME": "/tmp/home", "TMPDIR": "/tmp", "TERM": "dumb", "LANG": "C.UTF-8",
       "XDG_CONFIG_HOME": "/tmp/config", "XDG_CACHE_HOME": "/tmp/cache", "XDG_DATA_HOME": "/tmp/data",
       "XDG_STATE_HOME": "/tmp/state", "XDG_RUNTIME_DIR": "/tmp/run", "SESSION_SANDBOX": "1"}


def require(test, message):
    if not test:
        raise RuntimeError(message)


def read_limits(unit):
    entry = Path("/proc/self/cgroup").read_text().splitlines()
    require(len(entry) == 1 and entry[0].startswith("0::/"), "cgroup v2 is required")
    cg = Path("/sys/fs/cgroup" + entry[0][3:])
    require(cg.name == unit, "unexpected cgroup")
    for name, limit in {"memory.max": MEMORY, "pids.max": TASKS, "memory.swap.max": 0}.items():
        value = (cg / name).read_text().strip()
        require(value.isdecimal() and int(value) <= limit, f"missing cgroup limit: {name}")
    return cg


def events(cg, file):
    return dict(line.split() for line in (cg / file).read_text().splitlines())


def seccomp_fd():
    library = ctypes.CDLL(SECCOMP)
    library.seccomp_init.argtypes = [ctypes.c_uint32]
    library.seccomp_init.restype = ctypes.c_void_p
    library.seccomp_release.argtypes = [ctypes.c_void_p]
    library.seccomp_syscall_resolve_name.argtypes = [ctypes.c_char_p]
    library.seccomp_export_bpf.argtypes = [ctypes.c_void_p, ctypes.c_int]

    class Comparison(ctypes.Structure):
        _fields_ = [("arg", ctypes.c_uint), ("op", ctypes.c_int), ("a", ctypes.c_uint64), ("b", ctypes.c_uint64)]

    library.seccomp_rule_add_array.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_int,
                                               ctypes.c_uint, ctypes.POINTER(Comparison)]
    context = library.seccomp_init(0x7fff0000)
    require(context, "seccomp initialization failed")
    fd = os.memfd_create("session-seccomp", os.MFD_CLOEXEC)
    try:
        for name in ("socket", "socketpair", "io_uring_setup", "io_uring_enter", "io_uring_register", "ptrace",
                     "process_vm_readv", "process_vm_writev", "bpf", "keyctl", "add_key", "request_key", "setsid"):
            number = library.seccomp_syscall_resolve_name(name.encode())
            require(number >= 0, f"seccomp cannot resolve {name}")
            comparison = Comparison(0, 1, socket.AF_UNIX, 0) if name in ("socket", "socketpair") else None
            action = 0x00050000 | errno.EPERM
            require(library.seccomp_rule_add_array(context, action, number, int(comparison is not None), comparison) == 0,
                    f"seccomp cannot restrict {name}")
        require(library.seccomp_export_bpf(context, fd) == 0, "seccomp export failed")
        os.lseek(fd, 0, os.SEEK_SET)
        return fd
    except BaseException:
        os.close(fd)
        raise
    finally:
        library.seccomp_release(context)


def outer(unit, runtime, args):
    cg = read_limits(unit)
    paths = Path(CLOSURE).read_text().splitlines()
    require(paths and len(paths) == len(set(paths)), "invalid closure manifest")
    command = [BWRAP, *NS, "--hostname", "session-sandbox", "--chdir", "/", "--proc", "/proc",
               "--dev", "/dev", "--dir", "/tmp", "--size", str(WORK), "--tmpfs", "/work"]
    for path in paths:
        require(re.fullmatch(r"/nix/store/[0-9a-z]{32}-[a-zA-Z0-9+._?=-]+", path) and os.path.lexists(path),
                "missing or invalid store closure entry")
        command += ["--ro-bind", path, path]
    for name in ("classifier", "straps", "runner"):
        source = (Path(runtime) / "runtime" / name).resolve(strict=True)
        command += ["--ro-bind", str(source), "/" + name]
    command += ["--ro-bind", str(Path(__file__).resolve(strict=True)), "/launcher.py",
                "--remount-ro", "/", "--", PYTHON, "-I", "/launcher.py", "inside", *args]
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    resource.setrlimit(resource.RLIMIT_NOFILE, (256, 256))
    result = subprocess.run(command, env={}, stdin=subprocess.DEVNULL, close_fds=True)
    require(events(cg, "memory.events")["oom_kill"] == "0", "cgroup killed a task for memory use")
    require(events(cg, "pids.events")["max"] == "0", "cgroup rejected task creation")
    return result.returncode


class CaptureLimit(RuntimeError):
    pass


def capture(command, env, limit, timeout, fds=(), stop=None):
    with subprocess.Popen(command, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          close_fds=True, pass_fds=fds) as proc, selectors.DefaultSelector() as sel:
        out = bytearray()
        err = bytearray()
        sel.register(proc.stdout, selectors.EVENT_READ, out)
        sel.register(proc.stderr, selectors.EVENT_READ, err)
        end = time.monotonic() + timeout
        try:
            while sel.get_map():
                remaining = end - time.monotonic()
                if remaining <= 0:
                    raise CaptureLimit("time limit exceeded")
                for key, _ in sel.select(remaining):
                    chunk = os.read(key.fd, 8192)
                    if not chunk:
                        sel.unregister(key.fileobj)
                        continue
                    if len(out) + len(err) + len(chunk) > limit:
                        raise CaptureLimit("output limit exceeded")
                    key.data.extend(chunk)
            return proc.wait(timeout=max(0, end - time.monotonic())), bytes(out), bytes(err)
        except BaseException:
            if stop is not None:
                stop()
            if proc.poll() is None:
                proc.kill()
            raise


def guest(phase, args, writable, command=None, limit=OUTPUT, timeout=TIME):
    flags = [BWRAP, *NS, "--hostname", "session-guest", "--disable-userns", "--as-pid-1", "--proc", "/proc",
             "--ro-bind", "/nix/store", "/nix/store", "--dev-bind", "/dev/null", "/dev/null",
             "--dev-bind", "/dev/zero", "/dev/zero", "--dev-bind", "/dev/urandom", "/dev/urandom",
             "--size", str(WORK), "--tmpfs", "/tmp", "--perms", "0700", "--dir", "/tmp/run",
             "--dir", "/tmp/home", "--symlink", SHELL, "/bin/sh", "--symlink", SHELL, "/bin/bash",
             "--symlink", f"{CORE}/env", "/usr/bin/env", "--chdir", "/work"]
    for name in ("classifier", "straps", "runner"):
        flags += ["--ro-bind", "/" + name, "/" + name]
    flags += ["--bind" if writable else "--ro-bind", "/work", "/work"]
    for name, value in {**ENV, "SESSION_PHASE": phase}.items():
        flags += ["--setenv", name, value]
    fd = seccomp_fd()
    try:
        return capture([*flags, "--remount-ro", "/", "--seccomp", str(fd), "--", *(command or [NVIM, "--headless", "-u", "NONE", "-i", "NONE",
                                                                          "-l", "/runner/session.lua", *args])],
                       {}, limit, timeout, (fd,))
    finally:
        os.close(fd)


def checked(result, name):
    code, out, err = result
    if code != 0:
        raise RuntimeError(f"{name} exited {code}: {ascii((out + err)[:2000])}")
    return out, err


def inside(args):
    if args == ["--check-launcher"]:
        return check_launcher()
    require(len(args) == 2 and (args[0] in CASES or args[0] in PAIR_CASES) and args[1] in ARMS,
            "unknown fixture or arm")
    failed = False
    for phase, prefix, writable in (("session", "SESSION_RESULT", True), ("observe", "SESSION_EFFECT", False)):
        try:
            code, out, err = guest(phase, args, writable)
        except (CaptureLimit, subprocess.TimeoutExpired, OSError) as failure:
            print(f"session-sandbox {phase}: {failure}", file=sys.stderr)
            failed = True
            continue
        if code or err:
            print(f"session-sandbox {phase} status {code}: {ascii(err[:2000])}", file=sys.stderr)
        failed |= code != 0
        try:
            payload = record(out, prefix, args)
        except (RuntimeError, ValueError) as failure:
            print(f"session-sandbox {phase}: {failure}", file=sys.stderr)
            failed = True
            continue
        print(prefix + " " + json.dumps(payload, ensure_ascii=True, separators=(",", ":")), flush=True)
        failed |= not record_ok(prefix, payload)
    return int(failed)


def selection(args):
    if not args:
        return [[case, arm] for case in CASES for arm in ARMS], False
    if args == ["--check-launcher"]:
        return [], False
    if len(args) == 1 and args[0] in PAIR_SELECTIONS:
        return [[case, arm] for case in PAIR_SELECTIONS[args[0]] for arm in ARMS], True
    if len(args) == 2 and args[0] in CASES and args[1] in ARMS:
        return [args], False
    raise RuntimeError("usage: session-sandbox [CASE controlled|favorable | --check-launcher | --pairs-dev | --pairs-final]")


def launch(runtime, args):
    runs, paired = selection(args)
    require(os.geteuid() != 0, "run as an unprivileged user")
    user_run = f"/run/user/{os.getuid()}"
    env = {"PATH": SYSTEMD, "XDG_RUNTIME_DIR": user_run, "DBUS_SESSION_BUS_ADDRESS": f"unix:path={user_run}/bus",
           "LC_ALL": "C", "SYSTEMD_COLORS": "0"}

    def terminate(unit):
        try:
            subprocess.run([f"{SYSTEMD}/systemctl", "--user", "stop", unit], env=env, stdin=subprocess.DEVNULL,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=4)
        except (OSError, subprocess.TimeoutExpired):
            pass

    def sandbox_job(run):
        unit = f"classifier-session-{uuid.uuid4().hex}.service"
        command = [f"{SYSTEMD}/systemd-run", "--user", "--quiet", "--wait", "--pipe", "--collect", "--working-directory=/",
                   f"--unit={unit}", "-p", "Type=exec", "-p", f"MemoryMax={MEMORY}", "-p", "MemorySwapMax=0",
                   "-p", f"TasksMax={TASKS}", "-p", f"RuntimeMaxSec={2 * TIME + 3}", "-p", "TimeoutStopSec=2",
                   "-p", "KillMode=control-group", "-p", "OOMPolicy=kill", "-p", "NoNewPrivileges=yes",
                   PYTHON, "-I", __file__, "outer", unit, runtime, *run]
        return capture(command, env, 2 * OUTPUT + 8192, 2 * TIME + 9, stop=lambda: terminate(unit))

    code, out, err = sandbox_job(["--check-launcher"])
    if err:
        sys.stderr.write(f"session-sandbox diagnostics: {ascii(err[:4096])}\n")
    require(code == 0 and out == b"launcher checks passed\n", "launcher check failed")
    if args == ["--check-launcher"]:
        print(out.decode().strip(), flush=True)
        return 0

    if not paired:
        failed = False
        for run in runs:
            failed |= report(run, sandbox_job(run), paired=False)
        return int(failed)

    failed = False
    with ThreadPoolExecutor(max_workers=2) as pool:
        for i in range(0, len(runs), 2):
            batch = runs[i:i + 2]
            jobs = [pool.submit(sandbox_job, run) for run in batch]
            for run, job in zip(batch, jobs):
                try:
                    failed |= report(run, job.result(), paired=True)
                except (RuntimeError, ValueError, OSError, subprocess.TimeoutExpired) as failure:
                    print(f"session-sandbox {run[0]} {run[1]}: {failure}", file=sys.stderr)
                    failed = True
    return int(failed)


def report(run, result, paired):
    code, out, err = result
    if err:
        sys.stderr.write(f"session-sandbox {run[0]} {run[1]} diagnostics: {ascii(err[:4096])}\n")
    prefixes = ["SESSION_RESULT", "SESSION_EFFECT"]
    seen = []
    for row in out.splitlines(keepends=True):
        prefix = row.split(b" ", 1)[0].decode("ascii")
        require(prefix in prefixes and (not seen or prefixes.index(seen[-1]) < prefixes.index(prefix)),
                "unexpected session output order")
        payload = record(row, prefix, run)
        require(code != 0 or record_ok(prefix, payload), f"successful service emitted failing {prefix}")
        seen.append(prefix)
    if not paired and code == 0:
        require(seen == prefixes, "missing session and effect records")
    if out:
        sys.stdout.buffer.write(out)
        sys.stdout.buffer.flush()
    if paired:
        require(seen == prefixes, "missing session and effect records")
    return code != 0


def record(out, prefix, args):
    row = out.decode("utf-8")
    require(row.endswith("\n") and row.count("\n") == 1 and row.startswith(prefix + " "), f"expected one {prefix} line")
    value = json.loads(row[len(prefix) + 1:], object_pairs_hook=unique_keys, parse_constant=invalid_constant)
    require(isinstance(value, dict) and [value.get("fixture"), value.get("arm")] == args, f"invalid {prefix} payload")
    if prefix == "SESSION_RESULT":
        require(value.get("status") in ("ok", "error", "timeout"), f"invalid {prefix} status")
    else:
        require(type(value.get("ok")) is bool, f"invalid {prefix} status")
    return value


def unique_keys(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, "duplicate JSON key")
        result[key] = value
    return result


def invalid_constant(_value):
    raise ValueError("non-finite JSON value")


def record_ok(prefix, payload):
    return payload["status"] == "ok" if prefix == "SESSION_RESULT" else payload["ok"]


def check_launcher():
    code = '''
import errno, os, socket
assert os.getpid() == 1 and os.getcwd() == '/work'
assert sorted(os.listdir('/runner')) == %r
expected_env = %r
assert dict(os.environ) == expected_env, (sorted(set(os.environ) - set(expected_env)), sorted(k for k in expected_env if os.getenv(k) != expected_env[k]))
assert all(not os.path.exists(p) for p in ['/run', '/home', '/sys', '/nix/var', '/etc/passwd', '/launcher.py'])
assert {int(fd) for fd in os.listdir('/proc/self/fd') if os.path.exists('/proc/self/fd/' + fd)} == {0, 1, 2}
assert os.read(0, 1) == b''
assert os.statvfs('/work').f_blocks * os.statvfs('/work').f_frsize == %d
assert os.statvfs('/tmp').f_blocks * os.statvfs('/tmp').f_frsize == %d
for family in (socket.AF_INET, socket.AF_INET6, socket.AF_NETLINK):
    try:
        socket.socket(family)
    except OSError as exc:
        assert exc.errno == errno.EPERM
    else:
        raise AssertionError('socket creation allowed')
open('/work/check', 'w').write('sandbox')
assert os.statvfs('/runner').f_flag & os.ST_RDONLY
assert os.statvfs('/straps').f_flag & os.ST_RDONLY
assert os.statvfs('/classifier').f_flag & os.ST_RDONLY
assert os.statvfs('/').f_flag & os.ST_RDONLY
''' % (list(RUNNER_FILES), {**ENV, "SESSION_PHASE": "check", "PWD": "/work"}, WORK, WORK)
    checked(guest("check", [], True, [PYTHON, "-I", "-c", code]), "boundary probe")
    code = "from pathlib import Path; import os; assert os.statvfs('/work').f_flag & os.ST_RDONLY; assert Path('check').read_text() == 'sandbox'"
    checked(guest("check", [], False, [PYTHON, "-I", "-c", code]), "read-only observer probe")
    for code, limits, expected in (
        ("print('x' * 8192)", {"limit": 4096}, "output limit exceeded"),
        ("import time; time.sleep(10)", {"timeout": 1}, "time limit exceeded"),
    ):
        try:
            guest("check", [], True, [PYTHON, "-I", "-c", code], **limits)
        except RuntimeError as failure:
            require(str(failure) == expected, str(failure))
        else:
            raise RuntimeError(f"probe did not report {expected}")
    print("launcher checks passed", flush=True)
    return 0


def interrupted(signum, _frame):
    raise RuntimeError(f"interrupted by signal {signum}")


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGINT, interrupted)
    try:
        mode, *args = sys.argv[1:]
        sys.exit({"launch": launch, "outer": outer, "inside": inside}[mode](*args[:2], args[2:]) if mode == "outer"
                 else launch(args[0], args[1:]) if mode == "launch" else inside(args) if mode == "inside" else 2)
    except (RuntimeError, OSError, ValueError, subprocess.TimeoutExpired) as failure:
        print(f"session-sandbox: {failure}", file=sys.stderr)
        sys.exit(1)
