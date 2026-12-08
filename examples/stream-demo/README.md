# stream-demo

A Zig component that returns typed, non-byte streams to a Rust host.
It exports two async functions, declared in `world.wit`:

```wit
squares:   async func(count: u32) -> stream<u32>;
fibonacci: async func(count: u32) -> stream<u64>;
```

`squares(n)` streams the first `n` perfect squares, and `fibonacci(n)` the first `n` Fibonacci numbers.
Both stop at 64 elements.

## Building and running

From the repository root:

```sh
zig build stream-demo
cargo run --manifest-path examples/stream-demo/rust-host/Cargo.toml \
    -- zig-out/wasm/stream-demo.component.wasm
```

The host calls both functions, reads each stream to the end and checks the values:

```
squares(8)    -> [1, 4, 9, 16, 25, 36, 49, 64]
fibonacci(10) -> [0, 1, 1, 2, 3, 5, 8, 13, 21, 34]
OK
```

## How it works

Both exports use the [typed state-machine form](../../docs/bindings.md#typed-state-machine-form) and share one generic `StreamProducer` in `component.zig`.

`start` begins an asynchronous write of the whole stream and returns before it completes.
That's why the buffer being written lives in the task's `State` rather than on the stack.
