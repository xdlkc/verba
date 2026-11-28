#!/usr/bin/env bash
set -euo pipefail

export PATH="$HOME/.cargo/bin:$PATH"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

source "$ROOT/scripts/swiftpm.sh"

echo "==> Running Rust unit & HTTP integration tests..."
cargo test --manifest-path "$ROOT/Cargo.toml"

echo "==> Running Rust Clippy (-D warnings)..."
cargo clippy --manifest-path "$ROOT/Cargo.toml" --all-targets -- -D warnings

echo "==> Verifying macOS Swift package compilation..."
swiftpm build --package-path "$ROOT/macos"

echo "==> Running on-device audio and speech pipeline tests..."
swiftpm test --disable-xctest --package-path "$ROOT/macos"

echo "All Verba checks passed."
