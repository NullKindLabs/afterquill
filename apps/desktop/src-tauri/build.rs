fn main() {
    // updater.rs embeds the public key with option_env!; make sure changing the release build
    // variable always recompiles the crate (even when a debug/test build already exists).
    println!("cargo:rerun-if-env-changed=AFTERQUILL_TAURI_PUBLIC_KEY");
    tauri_build::build()
}
