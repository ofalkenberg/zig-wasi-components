# http-get

A tiny `curl` written in Zig.
The component sends a `GET` request to `https://example.com/` through `wasi:http`, then prints the status and the response body to stdout.

Everything it calls in `wasi:http`, `wasi:io` and `wasi:cli` goes through generated bindings, with no hand-written glue.

## Building and running

From the repository root:

```sh
zig build http-get
wasmtime run -S http=y zig-out/wasm/http-get.component.wasm
```

`-S http=y` enables `wasi:http` in Wasmtime.
You should see the status line followed by the page:

```
HTTP 200
<!doctype html><html lang=en><head>...<title>Example Domain</title>...
...</body></html>
```

## How it's built

`wit/world.wit` declares the `demo:httpget/client` world, which includes `wasi:cli/command@0.2.6` and adds the `wasi:http` imports.

`wit/deps/` holds the WASI 0.2.6 packages that world depends on, and you can copy it into your own project.

The `http-get` step in `build.zig` flattens `wit/` into a single file with `wasm-tools component wit` and generates the bindings from it.
[Working with WASI worlds](../../docs/wasi.md) walks through the same steps for your own world.

## Reading the code

Each WIT interface becomes a namespace in `bindings.zig`, with its types under `types` and its resource functions under `resources`.

So the request type is `bindings.wasi_http_types.types.outgoing_request`, and its constructor is `bindings.wasi_http_types.resources.outgoing_request.new(headers)`.

`component.zig` builds the request, passes it to `outgoing-handler.handle`, blocks on the returned future, and reads the body stream until it's closed.
To fetch another URL, change `default_url`.

If you just want to make HTTP requests, the [`wasi` convenience module](../../docs/wasi-module.md) wraps all of this in a single `wasi.http.fetch` call, request bodies included.
