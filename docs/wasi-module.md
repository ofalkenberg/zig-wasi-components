# The `wasi` convenience module

The generated WASI bindings expose the raw interfaces, with their resources, handles, streams and pollables.

The convenience modules wrap the common cases in plain Zig functions, so fetching a URL or reading a file takes a single call.

`zig_wasi_components.wasi` targets WASI 0.2, and `zig_wasi_components.wasi3` targets WASI 0.3.
Both offer the same API, apart from the [few differences](#wasi-03-the-wasi3-module) listed at the end.

If you'd rather write your component against `std.Io`, see [std.Io on WASI 0.3](std-io.md).

## Setup

Instantiate the module with your generated bindings:

```zig
const std = @import("std");
const bindings = @import("bindings");
const wasi = @import("zig_wasi_components").wasi.Wasi(bindings);
```

Zig only compiles the helpers you call, so your world only needs the interfaces behind those.
This world covers all of them, apart from the [unstable ones](#unstable-helpers):

```wit
package demo:wasidemo@0.1.0;

world demo {
  include wasi:cli/command@0.2.6;
  import wasi:http/outgoing-handler@0.2.6;
  import wasi:http/types@0.2.6;
}
```

`wasi:cli/command` brings in stdio, the terminal, clocks, randomness, the environment, exit, the filesystem and sockets.
Drop the two `wasi:http` imports if your component doesn't make HTTP requests.

[Working with WASI worlds](wasi.md) shows how to turn a world like this into bindings.

## The API

```zig
// Clocks
const ts   = wasi.clock.now();               // wasi:clocks/wall-clock
const sec  = wasi.clock.unixSeconds();       // fractional seconds
const t0   = wasi.clock.monotonic();         // nanoseconds, monotonic
wasi.clock.sleepMillis(50);
wasi.clock.sleepSeconds(1);
wasi.clock.sleepNanos(1_000_000);
wasi.clock.sleepUntil(t0 + 5 * std.time.ns_per_s);

// Randomness
var seed: [32]u8 = undefined;
wasi.random.bytes(&seed);                    // CSPRNG
const owned = try wasi.random.alloc(gpa, 64);
const n     = wasi.random.int();             // u64
const cheap = wasi.random.insecure.int();    // non-CSPRNG
wasi.random.insecure.bytes(&seed);

// Stdio (error.StreamClosed / error.StreamFailed)
try wasi.stdout.print("answer = {d}\n", .{42});
try wasi.stderr.write("oh no\n");
const input = try wasi.stdin.read(gpa, 4096); // up to 4096 bytes, stops at EOF

// Is anyone watching? (also isStderrTty, isStdinTty)
if (wasi.terminal.isStdoutTty()) { ... }

// Environment, args, cwd
for (wasi.environment.args()) |arg| { ... }
for (wasi.environment.vars()) |kv| { ... }   // .{ name, value }
if (wasi.environment.get("HOME")) |home| { ... }
if (wasi.environment.cwd()) |dir| { ... }

// Exit (does not return)
wasi.exit.success();                         // or failure(), withCode(u8)

// Files, see "Paths" below
try wasi.fs.writeFile("/tmp/hello.txt", "hi\n");
try wasi.fs.appendFile("/tmp/hello.txt", "again\n");
const text = try wasi.fs.readFile(gpa, "/tmp/hello.txt");
defer gpa.free(text);
if (wasi.fs.exists("/tmp/hello.txt")) { ... }
const meta = try wasi.fs.stat("/tmp/hello.txt"); // .kind, .size, .modified_seconds
try wasi.fs.mkdir("/tmp/new-dir");
try wasi.fs.rename("/tmp/a", "/tmp/b");           // same preopen on both sides
try wasi.fs.remove("/tmp/hello.txt");             // unlink a file
try wasi.fs.rmdir("/tmp/new-dir");
const entries = try wasi.fs.listDir(gpa, "/tmp"); // []Entry { kind, name }, free each name too
for (wasi.fs.preopens()) |p| { ... }              // (descriptor, guest path)

// DNS + TCP
const ips = try wasi.net.resolve(gpa, "example.com");
defer gpa.free(ips);
var conn = try wasi.net.connectTcp(ips[0], 80);
defer conn.close();
try conn.write("GET / HTTP/1.0\r\n\r\n");
const reply = try conn.readAll(gpa, 4096);
defer gpa.free(reply);

// HTTP
const body = try wasi.http.get(gpa, "https://example.com/");
defer gpa.free(body);

var resp = try wasi.http.fetch(gpa, .{
    .method = .post,
    .url = "https://api.example.com/things",
    .headers = &.{ .{ .name = "content-type", .value = "application/json" } },
    .body = "{\"hello\":\"world\"}",
});
defer resp.deinit();
// resp.status (u16), resp.headers ([]Header), resp.body ([]u8)
```

`stdout.print` and `stderr.print` format into a 4 KiB stack buffer and fail with `error.NoSpaceLeft` beyond that.
For longer output, format into your own buffer and call `write`.

`wasi.clock` also has `resolution` and `monotonicResolution`, plus the `timezone` and `utcOffset` helpers.

`http.Request` defaults to a `GET` with no headers and an empty body, so `.url` is the only required field.
`wasi.net.Address` is a `v4` / `v6` union with `family()` and `format()` methods.

Every slice a helper allocates with `gpa` is yours to free.
`readFile`, `http.get` and `http.fetch` read the whole content into memory, with no size limit.

The descriptors from `fs.preopens()` and the strings from `environment` are borrowed, so don't free or drop them.

### Unstable helpers

The timezone helpers need the unstable `clocks-timezone` WASI feature.
On WASI 0.2, `exit.withCode` also needs `cli-exit-with-code`.

Enable the feature when you flatten and embed the WIT, as [Working with WASI worlds](wasi.md#the-recipe) explains, and make sure the host provides it.
For `withCode`, that means `-S cli-exit-with-code` in Wasmtime.

## Paths

WASI has no global filesystem, only the directories the host preopens (`--dir` in Wasmtime).

The `fs` helpers of both modules pick the preopen whose path is the longest prefix of yours, compared component by component, and open the rest relative to it.

With `--dir /tmp`, `/tmp/foo` opens `foo` in that preopen, but `/tmpx/a.txt` doesn't match it.

Relative paths such as `out.txt` only match preopens with a relative name, like the `.` of `--dir .`.
Repeated slashes, `.` segments and trailing slashes don't affect matching.

A path outside every preopen fails with `error.NotPreopened` (`fs.exists` just returns false), and the host rejects `..` segments that climb above a preopen with `error.FsAccess`.

## Running the WASI 0.2 demo

`examples/wasi-demo/` is a complete `wasi:cli/command` component that goes through most helpers and ends with a GET of `https://example.com/`:

```sh
zig build wasi-demo
wasmtime run \
    -S http=y -S allow-ip-name-lookup \
    --env HOME=/home/user --dir /tmp \
    zig-out/wasm/wasi-demo.component.wasm hello world
```

`-S http=y` enables outbound HTTP, `-S allow-ip-name-lookup` enables DNS, and `--dir /tmp` makes `/tmp` the only preopen.

A component that calls `wasi.net.connectTcp` also needs `-S inherit-network`, or `connectTcp` fails.

## WASI 0.3: the `wasi3` module

`wasi3` gives you the same blocking functions on top of the streams, futures and async functions of WASI 0.3:

```zig
const wasi3 = @import("zig_wasi_components").wasi3.Wasi3(bindings);

try wasi3.stdout.print("now = {d}\n", .{wasi3.clock.monotonic()});
try wasi3.fs.writeFile("out.txt", "hi");
const text = try wasi3.fs.readFile(gpa, "out.txt");
const body = try wasi3.http.get(gpa, "http://example.com/");
```

The usual world is `wasi:cli/command@0.3.3`, and `examples/wasi-demo-p3/wit/cli.wit` is a [flattened copy](wasi.md#files-that-are-already-flattened) of it.

That world doesn't import `wasi:http`.
For the `http` helpers, add `import wasi:http/client@0.3.3;` and `import wasi:http/types@0.3.3;` to your world, and pass `-S http` to `wasmtime run`.

A few things differ from the 0.2 module:

- `clock.now()` returns a 0.3 `system-clock` instant, whose seconds are signed, and `clock.resolution()` returns nanoseconds as a `u64`.
- The timezone helpers are `timezoneId`, `utcOffset` (nanoseconds, as a `?i64`) and `timezoneDebugString`.
- `fs.Stat.modified_seconds` is a `?i64` instead of a `?u64`.
- `fs.rename` doesn't check that both paths are under the same preopen.
- `TcpStream.write` and `readAll` take a `*TcpStream`, like `close`.
- `http.Request` has no `body` field, because the blocking client [can't send a request body yet](limitations.md).

`zig build wasi-demo-p3` builds two examples.
`examples/wasi-demo-p3/component.zig` is a command that exercises the module:

```sh
wasmtime run -S p3,inherit-network=y,allow-ip-name-lookup=y \
    -W component-model-async,component-model-more-async-builtins \
    --dir . zig-out/wasm/wasi-demo-p3.component.wasm
```

`examples/wasi-demo-p3/http-check.zig` is a `wasi:http/service@0.3.3` guest.
It answers every request with a 200 whose headers report the result of an outbound `wasi3.http.fetch`:

```sh
wasmtime serve -S p3,cli \
    -W component-model-async,component-model-more-async-builtins \
    zig-out/wasm/wasi-http-check.component.wasm
curl -i http://127.0.0.1:8080/
```
