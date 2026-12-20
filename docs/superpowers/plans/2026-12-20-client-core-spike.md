# Client core: uniffi C# async spike result

Decision: async mode is `native`. uniffi `async fn` is rendered as `Task<T>` by the C# bindings.

- `UNIFFI_VERSION` = `0.28.3` (pinned with `=0.28.3`, feature `tokio`).
- `uniffi-bindgen-cs` = `v0.9.2+v0.28.3` (latest tag, NordSecurity/uniffi-bindgen-cs), installed with
  `cargo install uniffi-bindgen-cs --git https://github.com/NordSecurity/uniffi-bindgen-cs --tag 'v0.9.2+v0.28.3'`.
- Generation: `uniffi-bindgen-cs --library target/debug/libspike.so --out-dir app` (library mode, no UDL).
- Spike crate (throwaway, outside the repo): `~/spikes/uniffi-cs/`, with
  `#[uniffi::export(async_runtime = "tokio")] async fn ping(ms: u64) -> String` and a
  `#[uniffi::export(callback_interface)] trait Listener { fn on_event(&self, n: u32); }`.
- Result with .NET 9 console app: `await SpikeMethods.Ping(10)` returned `pong` and the listener received 3 events
  (`event 1`, `event 2`, `event 3`). The await resumes normally; no manual completion wrapper is needed.
- Notes: generated types are `internal` (same-assembly use, or wrap them in a public facade); an async export needs
  `async_runtime = "tokio"` and the `tokio` uniffi feature; a callback interface cannot be an argument-free global,
  so the spike registered it through `set_listener(Box<dyn Listener>)`.
- Caveat: run on `fondev-linux` (Linux, `libspike.so`) because `fondev-win` was not reachable. Async semantics do not
  depend on the OS, but the Windows run (`spike.dll`) is still to be confirmed in Task 12.
