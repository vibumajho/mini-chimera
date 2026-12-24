# mini-chimera-nrpn-poc recipes.
# Tools: zig 0.17.1, just 1.40.0, Swift 6.4, uv (for the test runner).

default:
    @just --list

# Build the standalone GUI (`au` builds the component; `test` builds engine tests).
build:
    zig build

# Run the desktop GUI (ReleaseSafe).
run:
    zig build run -Doptimize=ReleaseSafe

# Build the engine test executable once, then run Scripts/run_tests.py over it.
test:
    zig build test

# Build the virtual-MIDI protocol test executable once, then run
# Scripts/run_tests.py over it (engine-independent: runs without the engine
# catalog changes).
test-virtual-midi:
    zig build test-virtual-midi test-vm-engine

# Build only the standalone AUv2 component (no app bundle or registration).
au: au-selftest
    uv run --no-project python3 Scripts/build_au.py

# Verify the generated component bundle without installing or registering it.
au-verify:
    uv run --no-project python3 Scripts/register_au.py

# Validate the separately installed component with auval.
au-validate:
    uv run --no-project python3 Scripts/register_au.py --validate

# Prove the component packager's structural-data validation and refusals.
au-selftest:
    uv run --no-project python3 Scripts/build_au.py --selftest

# Build and run the concurrency-bridge scenarios.
test-bridge:
    mkdir -p zig-out/tests
    clang -std=c11 -O2 -Wall -Wextra -ISwiftPackages/MiniChimera/Sources/ChimeraBridge/include SwiftPackages/MiniChimera/Sources/ChimeraBridge/ChimeraBridge.c SwiftPackages/MiniChimera/Tests/ChimeraBridgeTests/test_bridge.c -o zig-out/tests/chimera_bridge_test -lpthread
    uv run --no-project python3 Scripts/run_tests.py zig-out/tests/chimera_bridge_test

# Build and run the C host-smoke test over the built AUv2 component (event-list-only MIDI).
test-component-host:
    clang -std=c11 -O2 -Wall -Wextra -fblocks SwiftPackages/MiniChimera/Tests/ComponentHostTests/component_host.c -o zig-out/tests/component_host_test -framework AudioToolbox -framework CoreFoundation -framework CoreMIDI -ldl
    uv run --no-project python3 -c "import subprocess, sys; sys.exit(subprocess.run([sys.argv[1]], timeout=20).returncode)" zig-out/tests/component_host_test

# Run all Swift protocol, render-engine, state, and component tests.
test-swift:
    MACOSX_DEPLOYMENT_TARGET=14.0 swift test --package-path SwiftPackages/MiniChimera --build-system native --parallel --triple "$(uname -m)-apple-macos14.0" -Xswiftc -target -Xswiftc "$(uname -m)-apple-macos14.0" -Xcc -DCH_DOUBLE=1 -Xlinker "{{justfile_directory()}}/zig-out/lib/libChimeraUI.a" -Xlinker -framework -Xlinker CoreMIDI -Xlinker -framework -Xlinker OpenGL

# Remove build outputs and caches.
clean:
    rm -rf zig-out .zig-cache .build SwiftPackages/MiniChimera/.build
