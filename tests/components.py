#!/usr/bin/env python3
"""Compile generated bindings, validate components, and exercise the ABI."""

import argparse
import os
from pathlib import Path
import resource
import signal
import subprocess
import tempfile

MODES = ("Debug", "ReleaseSmall")

WASMTIME_FEATURES = (
    "component-model-implements,component-model-async,"
    "component-model-more-async-builtins,component-model-async-stackful,"
    "component-model-fixed-length-lists,component-model-error-context"
)


def run(*args, input=None, preexec_fn=None):
    result = subprocess.run(
        [str(arg) for arg in args], capture_output=True, text=True, timeout=60, input=input,
        preexec_fn=preexec_fn,
    )
    if result.returncode:
        raise RuntimeError(
            f"Command failed: {' '.join(str(arg) for arg in args)}\n"
            f"{result.stdout}{result.stderr}"
        )
    return result.stdout


def invoke(component, call, expected):
    actual = run("wasmtime", "run", "-W", WASMTIME_FEATURES,
                 "--invoke", call, component).strip()
    if actual != expected:
        raise AssertionError(f"{call}: expected {expected!r}, got {actual!r}")


def run_command(component, *options, input=None, preexec_fn=None):
    """Calls `run` on a std.Io fixture and returns what it printed."""
    return run("wasmtime", "run", *options, "-W", f"{WASMTIME_FEATURES},component-model-threading",
               "--invoke", "run()", component, input=input, preexec_fn=preexec_fn)


def expect_checks(name, checks, output):
    """The fixture must print one "ok" line per check, in order, then Wasmtime prints the `ok` it returned."""
    if output.splitlines() != [f"ok: {check}" for check in checks] + ["ok"]:
        raise AssertionError(f"{name}:\n{output}")


class World:
    """One world of one fixture. Neither the WIT check nor the bindings
    depend on the optimisation mode, so both run once."""

    def __init__(self, repo, generator, work, source, world, wit, *, all_features=False, std_io=False):
        self.repo = repo
        self.work = work
        self.source = source
        self.world = world
        self.wit = wit
        self.features = ("--all-features",) if all_features else ()
        # `wasi3.Io` guests target wasm32-wasi for std's file handles and export their function table for `thread.new-indirect`.
        self.std_io = std_io
        # The reference parser must accept the input before it tests our generator.
        run("wasm-tools", "component", "wit", *self.features, wit)
        self.bindings = work / f"{source}.bindings.zig"
        self.bindings.write_text(run(generator, "gen", wit, world))

    def build(self, mode):
        tests = self.repo / "tests"
        out = self.work / f"{self.source}-{mode}"
        out.mkdir()
        core = out / "core.wasm"
        run(
            os.environ.get("ZIG", "zig"), "build-exe",
            "-target", "wasm32-wasi" if self.std_io else "wasm32-freestanding", "-O", mode,
            "-fno-entry", "-rdynamic", *(("--export-table",) if self.std_io else ()),
            "--dep", "bindings", "--dep", "zig_wasi_components",
            f"-Mroot={tests / (self.source + '.zig')}",
            "--dep", "zig_wasi_components", f"-Mbindings={self.bindings}",
            f"-Mzig_wasi_components={self.repo / 'src/root.zig'}",
            f"-femit-bin={core}",
        )
        if self.std_io and "wasi_snapshot_preview1" in run("wasm-tools", "print", core):
            raise AssertionError(f"{self.source}: the core module still imports WASI preview 1")
        embedded = out / "embedded.wasm"
        run("wasm-tools", "component", "embed", *self.features, self.wit, core,
            "--world", self.world, "-o", embedded)
        component = out / "component.wasm"
        run("wasm-tools", "component", "new", embedded, "-o", component)
        run("wasm-tools", "validate", "--features", "all", component)
        return component


class Pair:
    """A guest whose imports are answered by a second component built
    from the same WIT."""

    def __init__(self, repo, generator, work, name, no_imports=True, wit=None,
                 all_features=False, std_io=False):
        wit = wit or repo / "tests" / f"{name}.wit"
        self.name = name
        self.work = work
        self.no_imports = no_imports
        self.guest = World(repo, generator, work, name, "demo", wit,
                           all_features=all_features, std_io=std_io)
        self.provider = World(repo, generator, work, f"{name}-provider",
                              "provider", wit, all_features=all_features)

    def link(self, mode):
        guest = self.guest.build(mode)
        provider = self.provider.build(mode)
        linked = self.work / f"{self.name}-linked-{mode}.wasm"
        imports = ("--no-imports",) if self.no_imports else ()
        run("wasm-tools", "compose", guest, "-d", provider, *imports, "-o", linked)
        return linked


class Chain(Pair):
    """Exercise exports that receive another component's resource handles."""

    def __init__(self, repo, generator, work, name):
        super().__init__(repo, generator, work, name)
        wit = repo / "tests" / f"{name}.wit"
        self.middle = World(repo, generator, work, f"{name}-middle", "middle", wit)

    def link(self, mode):
        guest = self.guest.build(mode)
        config = self.work / f"{self.name}-{mode}.yml"
        config.write_text(
            "instantiations:\n"
            "  root:\n"
            "    arguments:\n"
            f"      test:{self.name}/i: provider\n"
            f"      test:{self.name}/user: middle\n"
            "  middle:\n"
            "    dependency: middle\n"
            "    arguments:\n"
            f"      test:{self.name}/i: provider\n"
            "  provider:\n"
            "    dependency: provider\n"
            "dependencies:\n"
            f"  middle: {self.middle.build(mode)}\n"
            f"  provider: {self.provider.build(mode)}\n"
        )
        linked = self.work / f"{self.name}-linked-{mode}.wasm"
        run("wasm-tools", "compose", guest, "-c", config, "-o", linked)
        return linked


SCOPE_VALUE = "{prefix: 7, x: 4294967297, kind: large}"

SCOPE_CALLS = (
    ("test:scopes/first.echo({value: 255, kind: large})", "{value: 255, kind: large}"),
    ("renamed.echo({value: 4294967297, kind: large})", "{value: 4294967297, kind: large}"),
    (f"test:scopes/api.echo(some({SCOPE_VALUE}))", f"some({SCOPE_VALUE})"),
    ("test:scopes/api.echo(none)", "none"),
    (f"test:scopes/api.echo-list([{SCOPE_VALUE}, {SCOPE_VALUE}])", f"[{SCOPE_VALUE}, {SCOPE_VALUE}]"),
    ("test:scopes/api.echo-list([])", "[]"),
    (f"top-echo({SCOPE_VALUE})", SCOPE_VALUE),
    (f"inline-api.echo({SCOPE_VALUE})", SCOPE_VALUE),
    ("inline-api.local-echo({x: 4294967297})", "{x: 4294967297}"),
)

# The last two values count destructor calls to verify ownership.
BORROWS_RUN = "[4, 22, 20, 7, 20, 9, 124, 20, 11, 26, 21, 1300, 300, 1, 2]"

IDENTIFIER_CALLS = (
    ("run()", "2062"),
    ("switch(17, some(25))", "some(42)"),
    ("switch(17, none)", "none"),
)

OPTION_CALLS = (
    ("echo", ("none", "some(none)", "some(some(42))")),
    ("echo-deep", ("none", "some(none)", "some(some(none))", "some(some(some(none)))", "some(some(some(some(42))))")),
    ("echo-complex", ("none", "some(none)", "some(some(ok(42)))", 'some(some(err("oops")))')),
    ("echo-list", ("[]", "[none, some(none), some(some(42))]")),
    ("echo-outcomes", ("[]", '[ok(42), err("oops"), ok(4294967295)]')),
    ("echo-complex-list", ("[]", '[none, some(none), some(some(ok(42))), some(some(err("oops")))]')),
    ("echo-value", ("{before: 7, field: some(none), after: 4294967297}",)),
    ("echo-choice", ("empty", "wrap(none)", "wrap(some(none))", "wrap(some(some(42)))")),
    ("echo-many", ("(none, some(none), some(some(42)), none, some(none), some(some(7)))",)),
)


STD_IO_CHECKS = (
    "async tasks run to completion",
    "canceling a sleeping task",
    "group producers feed a queue",
    "canceling a group",
    "a canceled Group.await reports it after its last member finishes",
    "select returns the first timeout",
    "mutex under contention",
    "a canceled lock waiter does not swallow the unlock",
    "a timed event wait times out",
    "over-aligned task arguments",
    "stdin lines until end of stream",
    "write a file and read it back",
    "stat matches what was written",
    "positional reads see every line",
    "a seek waits for a streaming write in flight",
    "atomic file replaced into place",
    "exclusive create refuses a dangling symlink",
    "symlink and readLink",
    "rename keeps the contents",
    "directory listing",
    "cabi_realloc uses the root's wit_allocator",
    "copied import results do not pile up",
    "missing file is FileNotFound",
    "existing directory is PathAlreadyExists",
    "paths outside the preopens are refused",
    "deleteTree removes everything",
    "a failed preopen load can be retried",
    "tcp echo through HostName.connect",
    "concurrent writers share one tcp stream",
    "a shutdown during a gate handoff still sends the FIN",
    "a read after shutdown(recv) ends at once",
    "shutdown(recv) ends a read blocked on a quiet peer",
    "a batch that can't launch everything leaves nothing running",
    "canceling a blocked accept",
    "lookup results do not pile up",
    "a reused Call returns its new result",
    "receiveTimeout on a quiet socket",
    "udp send and receive",
    "oversized datagram is truncated",
    "connected UDP stream reads and writes datagrams",
)


STD_IO_MINIMAL_CHECKS = (
    "a task runs and sleeps",
    "stdin is empty when the world has none",
)

# Added to the wasi:cli package of the bundled 0.3.3 WIT.
STD_IO_MINIMAL_WORLD = """
world std-io-minimal {
  import wasi:clocks/monotonic-clock@0.3.3;
  import wasi:clocks/system-clock@0.3.3;
  import stdout;
  export run;
}
"""


# Also added to the wasi:cli package.
# The provider stands in for the host's stdin and stderr, and holds their verdicts back.
HELD_VERDICT_WORLDS = """
interface held-verdict {
  feed-stdin: func();
  fail-stdin: func();
  stop-reading-stderr: func();
  fail-stderr: func();
}

world demo {
  import wasi:clocks/monotonic-clock@0.3.3;
  import wasi:clocks/system-clock@0.3.3;
  import stdin;
  import stdout;
  import stderr;
  import held-verdict;
  export run;
}

world provider {
  export stdin;
  export stderr;
  export held-verdict;
}
"""

HELD_VERDICT_CHECKS = (
    "the data comes without waiting for the verdict",
    "a read waiting for the verdict can be canceled",
    "the verdict goes to the next read",
    "then stdin is at end of stream",
    "a write waiting for the verdict can be canceled",
    "the verdict goes to the next write",
    "then every write reports it",
)


def check_std_io(component, root):
    (root / "data").mkdir(parents=True)
    (root / "data" / "marker").write_text("")
    output = run_command(component, "-S", "p3,inherit-network,allow-ip-name-lookup",
                         "--dir", f"{root}::.", "--dir", f"{root / 'data'}::/data", input="one\ntwo\n")
    expect_checks("std-io", STD_IO_CHECKS, output)


SHORT_WRITE_CHECKS = (
    "a write the host stops partway reports the host's error",
    "the host wrote part of it before failing",
)

# Between the header and the end of the data that tests/short-write.zig writes.
SHORT_WRITE_LIMIT = 6000


def limit_file_size():
    # Past the limit, writes fail with EFBIG instead of killing Wasmtime.
    signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
    resource.setrlimit(resource.RLIMIT_FSIZE, (SHORT_WRITE_LIMIT, SHORT_WRITE_LIMIT))


def check_short_write(component, root):
    root.mkdir()
    # With the cache off, the limit only applies to the guest's file.
    output = run_command(component, "-C", "cache=n", "-S", "p3", "--dir", f"{root}::.", preexec_fn=limit_file_size)
    expect_checks("short-write", SHORT_WRITE_CHECKS, output)


def check_stdout_errors(generator, work):
    wit = work / "empty.wit"
    wit.write_text("package test:empty; world demo {}")
    for args in ((), ("dump", wit), ("gen", wit, "demo")):
        with wit.open("rb") as read_only:
            result = subprocess.run([generator, *args], stdout=read_only,
                                    stderr=subprocess.PIPE, text=True, timeout=60)
        if result.returncode == 0 or "WriteFailed" not in result.stderr:
            raise AssertionError(f"{args} failed to report a stdout write error")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", type=Path, default=Path(__file__).resolve().parent.parent)
    parser.add_argument("--generator", type=Path)
    args = parser.parse_args()
    repo = args.repo.resolve()
    generator = (args.generator or repo / "zig-out/bin/zig_wasi_components").resolve()
    with tempfile.TemporaryDirectory(prefix="zig-wasi-components-") as directory:
        work = Path(directory)
        check_stdout_errors(generator, work)
        http_wit = work / "http.wit"
        http_wit.write_text(run("wasm-tools", "component", "wit", repo / "examples/wasi-demo/wit"))

        scopes = World(repo, generator, work, "scopes", "demo", repo / "tests/scopes.wit")
        http = World(repo, generator, work, "http-finish", "demo", http_wit)
        identifiers = Pair(repo, generator, work, "identifiers")
        # A world `use` declaration retains structural type imports.
        options = Pair(repo, generator, work, "options", no_imports=False)
        simple = [Pair(repo, generator, work, name) for name in ("resources", "async-types", "shadowing", "fixed-lists")]
        borrows = Chain(repo, generator, work, "borrows")
        p3 = repo / "examples/wasi-demo-p3"
        p3_worlds = [
            World(repo, generator, work, source, world, p3 / wit, all_features=True)
            for source, world, wit in (
                ("wasi-p3-imports", "imports", "wit/cli.wit"),
                ("wasi-p3-command", "command", "wit/cli.wit"),
                ("wasi-p3-service", "service", "wit-http/http.wit"),
                ("wasi-p3-service-state", "service", "wit-http/http.wit"),
                ("wasi-p3-filter", "filter", "wit-http/http.wit"),
            )
        ]
        std_io = World(repo, generator, work, "std-io", "command", p3 / "wit/cli.wit",
                       all_features=True, std_io=True)
        short_write = World(repo, generator, work, "short-write", "command", p3 / "wit/cli.wit",
                            all_features=True, std_io=True)
        cli = (p3 / "wit/cli.wit").read_text()

        def extend_cli(name, worlds):
            wit = work / f"{name}.wit"
            wit.write_text(cli.replace("package wasi:clocks@0.3.3 {", worlds + "package wasi:clocks@0.3.3 {", 1))
            return wit

        std_io_minimal = World(repo, generator, work, "std-io-minimal", "std-io-minimal",
                               extend_cli("std-io-minimal", STD_IO_MINIMAL_WORLD), all_features=True, std_io=True)
        held_verdict = Pair(repo, generator, work, "held-verdict", no_imports=False,
                            wit=extend_cli("held-verdict", HELD_VERDICT_WORLDS), all_features=True, std_io=True)
        expected_run = {"resources": "4294967314", "async-types": "true", "shadowing": "54321", "fixed-lists": "true"}

        for mode in MODES:
            component = scopes.build(mode)
            for call, expected in SCOPE_CALLS:
                invoke(component, call, expected)
            print(f"{mode}: scoped and renamed types round-trip", flush=True)

            linked = identifiers.link(mode)
            for call, expected in IDENTIFIER_CALLS:
                invoke(linked, call, expected)
            print(f"{mode}: keyword identifiers and imported calls round-trip", flush=True)

            for pair in simple:
                invoke(pair.link(mode), "run()", expected_run[pair.name])
                print(f"{mode}: {pair.name} run across component boundaries", flush=True)

            invoke(borrows.link(mode), "run()", BORROWS_RUN)
            print(f"{mode}: borrowed and owned handles cross export thunks", flush=True)

            linked = options.link(mode)
            invoke(linked, "run()", "true")
            for function, values in OPTION_CALLS:
                for value in values:
                    invoke(linked, f"{function}({value})", value)
            print(f"{mode}: options run across component boundaries", flush=True)

            run("wasmtime", "run", "-S", "http", http.build(mode))
            print(f"{mode}: HTTP body failure returns without double-drop", flush=True)

            for world in p3_worlds:
                world.build(mode)
            print(f"{mode}: WASI 0.3.3 imports, command, HTTP service and filter bindings validate", flush=True)

            check_std_io(std_io.build(mode), work / f"std-io-root-{mode}")
            print(f"{mode}: std.Io runs on WASI 0.3.3 and cooperative threads", flush=True)

            check_short_write(short_write.build(mode), work / f"short-write-root-{mode}")
            print(f"{mode}: a file write the host stops partway reports the host's error", flush=True)

            expect_checks("std-io-minimal", STD_IO_MINIMAL_CHECKS, run_command(std_io_minimal.build(mode), "-S", "p3"))
            print(f"{mode}: std.Io works in a world with only stdout and the clocks", flush=True)

            expect_checks("held-verdict", HELD_VERDICT_CHECKS, run_command(held_verdict.link(mode), "-S", "p3"))
            print(f"{mode}: stdin reads and stderr writes waiting on a held verdict can be canceled", flush=True)


if __name__ == "__main__":
    main()
