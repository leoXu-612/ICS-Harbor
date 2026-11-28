"""Run only in a disposable, already prepared Sikarugir wrapper, never a user prefix."""
from pathlib import Path
import argparse, ctypes, os, shutil, struct, subprocess, tempfile, time

p = argparse.ArgumentParser()
p.add_argument("wrapper", type=Path)
p.add_argument("bin", type=Path, help="SwiftPM debug bin directory with Modules and Resources")
args = p.parse_args()
wrapper, build = args.wrapper.resolve(), args.bin.resolve()
contents = wrapper / "Contents"
marker = wrapper.parent / ".catalog-close-fixture"
if not marker.is_file() or marker.read_text().strip() != str(wrapper):
    p.error("explicit disposable fixture marker required")
prefix = contents / "SharedSupport/prefix"
if not (prefix / "drive_c/windows/system32/kernel32.dll").is_file():
    p.error("initialize the synthetic prefix first")
test = Path(__file__).resolve().parent
repo = test.parents[2]
libproc = ctypes.CDLL("/usr/lib/libproc.dylib")
engine = (contents / "SharedSupport/wine").resolve()
def wait(fn, seconds=40):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        result = fn()
        if result: return result
        time.sleep(.1)
    raise AssertionError(f"fixture timed out: {fn}")
def lookup(path):
    for row in subprocess.check_output(["ps", "-Aww", "-o", "pid=,comm="], text=True).splitlines():
        parts = row.strip().split(maxsplit=1)
        if len(parts) != 2 or parts[1].casefold() != path.casefold(): continue
        buf = ctypes.create_string_buffer(4096)
        pid = int(parts[0])
        if libproc.proc_pidpath(pid, buf, len(buf)) > 0 and Path(os.fsdecode(buf.value)).resolve().is_relative_to(engine):
            return pid
    return None

with tempfile.TemporaryDirectory() as temp:
    tmp = Path(temp)
    driver = tmp / "driver"
    subprocess.run(["swiftc", "-parse-as-library", "-I", build / "Modules", test / "driver.swift",
                    repo / "Sources/Harbor/Support/AppPaths.swift",
                    repo / "Sources/Harbor/Services/CatalogWindowCloser.swift", *sorted((build / "HarborCore.build").glob("*.o")),
                    "-o", driver], check=True)
    (tmp / "Harbor_Harbor.bundle").symlink_to(build / "Harbor_Harbor.bundle")
    subprocess.run([test.parent / "build.sh", tmp / "fixture.exe", "tests/fixture.c"], check=True)
    case = Path(tempfile.mkdtemp(prefix="harbor-close-test-", dir=prefix / "drive_c"))
    def launch(name):
        exe = case / (name + ".exe")
        shutil.copyfile(tmp / "fixture.exe", exe)
        dos = "C:\\" + case.name + "\\" + exe.name
        with (case / (name + ".log")).open("w") as log:
            subprocess.Popen([contents / "MacOS/launcher", "WSS-installer", exe], stdout=log, stderr=log)
        wait(lambda: Path(str(exe)+"r").exists(), 90)
        return exe, dos, wait(lambda: lookup(dos))
    def send(dos, pid, expected, stale=False, selected=wrapper):
        start = time.monotonic()
        call = subprocess.run([driver, selected, dos, str(pid)], capture_output=True, text=True, timeout=48, env=dict(os.environ, STALE_FIXTURE=str(int(stale))))
        print(f"{pid} {dos}: {call.stdout.strip()} [{call.returncode}; {time.monotonic()-start:.2f}s]", flush=True)
        assert (call.returncode == 0) == expected and "回执" not in call.stdout, (call.stdout, call.stderr)
        return call.stdout.strip()
    normal, a, first = launch("Document & 50% 甲")
    neighbor, b, second = launch("Save")
    assert first != second
    # The PID/engine still match but this different prefix has no server.
    # Even a launcher that would report success must never be invoked.
    cold = tmp / "Cold.app"
    (cold / "Contents/SharedSupport/prefix").mkdir(parents=True)
    (cold / "Contents/SharedSupport/wine").symlink_to(engine)
    (cold / "Contents/MacOS").mkdir()
    spy = cold / "Contents/MacOS/launcher"
    spy.write_text('#!/bin/sh\ntouch "$0.started"\n')
    spy.chmod(0o700)
    send(a, first, False, selected=cold)
    assert not Path(str(spy)+".started").exists()

    # A launcher that starts the helper after expiration cannot close later,
    # even with the correct PID/path and a stray grant.
    late = case / "late"
    late.mkdir()
    expired = int((time.time()+11644473600-10)*10**7)
    (late / "request.bin").write_bytes(struct.pack("<QI", expired, first) + a.encode("utf-16le"))
    (late / "go").write_bytes(struct.pack("<Q", expired))
    exe = late / "catalog-window-close.exe"
    shutil.copy2(repo / "Sources/Harbor/Resources/catalog-window-close.exe", exe)
    with (late / "launcher.log").open("w") as log:
        subprocess.Popen([contents / "MacOS/launcher", "WSS-installer", exe], stdout=log, stderr=log)
    wait(lambda: (late / "status").exists() and (late / "status").read_bytes(), 90)
    assert (late / "status").read_bytes() == b"I" and not Path(str(normal)+"q").exists()
    print("cold-prefix launcher untouched; expired helper refused", flush=True)
    send(a, first, False, stale=True)
    send(b, first, False)
    send(a, 2147483647, False)
    send("C:\\windows\\explorer.exe", first, False)
    send(a, first, True)
    wait(lambda: lookup(a) is None)
    assert Path(str(normal)+"q").read_bytes() == b"1" and not Path(str(neighbor)+"q").exists()
    send(b, second, True)
    wait(lambda: Path(str(neighbor)+"q").exists())
    send(b, second, False)
    assert lookup(b) == second and Path(str(neighbor)+"q").read_bytes() == b"1"
    twins, c, third = launch("Two documents")
    send(c, third, False)
    assert lookup(c) == third and not Path(str(twins)+"q").exists()
    print(f"PASS; markers: {case}; surviving fixture windows exit on their own timer", flush=True)
