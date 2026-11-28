# Keep Rust and Swift on the same SDK. CLT's newer SDK requires SwiftUI macros
# supplied only with Xcode. Its test frameworks also use a different layout.
verba_clt=/Library/Developer/CommandLineTools
if [[ "$(xcode-select -p)" == "$verba_clt" && -d "$verba_clt/SDKs/MacOSX26.5.sdk" ]]; then
  export SDKROOT="${SDKROOT:-$verba_clt/SDKs/MacOSX26.5.sdk}"
else
  verba_clt=""
fi

swiftpm() {
  local command="$1" clt="$verba_clt"
  shift
  if [[ -n "$clt" ]]; then
    local view="$ROOT/macos/.build/platform/CommandLineTools"
    mkdir -p "$view/Developer/Library"
    ln -sfn "$clt/SDKs" "$view/SDKs"
    ln -sfn "$clt/usr" "$view/usr"
    ln -sfn "$clt/Library" "$view/Library"
    ln -sfn "$clt/Library/Developer/usr" "$view/Developer/usr"
    ln -sfn "$clt/Library/Developer/Frameworks" "$view/Developer/Library/Frameworks"
    DEVELOPER_DIR="$view" "$view/usr/bin/swift" "$command" --toolchain "$view" \
      -Xswiftc -plugin-path -Xswiftc "$clt/usr/lib/swift/host/plugins/testing" "$@"
  else
    swift "$command" "$@"
  fi
}
