# mini-chimera-nrpn-poc recipes.
# Tools: zig 0.17.1, just 1.40.0, uv (for the test runner).

default:
    @just --list

# Build everything (the GUI executable; `test` builds the engine test binary).
build:
    zig build

# Run the desktop GUI (ReleaseSafe).
run:
    zig build run -Doptimize=ReleaseSafe

# Build the engine test executable once, then run Scripts/run_tests.py over it.
test:
    zig build test

# Remove build outputs and caches.
clean:
    rm -rf zig-out .zig-cache
