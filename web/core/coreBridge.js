/**
 * Beyond Sight — WebAssembly Core Bridge
 *
 * Dynamically loads the compiled Rust `beyond-sight-core` WebAssembly bundle
 * from `./wasm/beyond_sight_core.js` when present, and falls back gracefully to
 * the pure-JS parity engine (`./physics.js`) for zero-build local development.
 */

let wasmModule = null;
let wasmLabel = "JS Core (Parity)";
let loadAttempted = false;

export async function initCoreBackend() {
  if (loadAttempted) return { wasm: wasmModule, label: wasmLabel };
  loadAttempted = true;
  try {
    const mod = await import("./wasm/beyond_sight_core.js");
    if (typeof mod.default === "function") {
      await mod.default();
    }
    wasmModule = mod;
    wasmLabel = typeof mod.beyond_sight_core_version === "function"
      ? `Rust WASM (${mod.beyond_sight_core_version()})`
      : "Rust WASM Core";
  } catch {
    wasmModule = null;
    wasmLabel = "JS Core (Parity)";
  }
  return { wasm: wasmModule, label: wasmLabel };
}

export function getCoreBackend() {
  return { wasm: wasmModule, label: wasmLabel };
}
