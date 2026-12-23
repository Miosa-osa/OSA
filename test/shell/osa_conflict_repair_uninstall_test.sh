#!/usr/bin/env bash
# test/shell/osa_conflict_repair_uninstall_test.sh
#
# Self-contained regression tests for:
#   1. `osa uninstall [--purge] [--yes]` in bin/osa and scripts/install.sh
#   2. Pre-boot conflict-marker guard in bin/osa (setup/serve/doctor/run/default)
#   3. `osa repair [--latest]` self-healing a conflicted checkout + backup patch
#   4. `osa update` rolling back a conflicting stash apply (never leaving markers)
#   5. `osa update --discard-local` succeeding on an already-conflicted checkout
#   6. Subcommand/help compatibility and syntax checks
#
# Uses throwaway temp git repos, temp HOME/OSA_HOME, and fake mix/cargo/curl/lsof.
# Never touches real ~/.osa, real ~/.local/bin, /usr/local/bin, or port 9089.
#
# Usage: bash test/shell/osa_conflict_repair_uninstall_test.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$HERE/../.." && pwd)"

TMP_BASE="${TMPDIR:-/tmp}"
TMP="$(mktemp -d "${TMP_BASE%/}/osa-conflict-repair-test.XXXXXX")"
PIDS_TO_CLEAN=()

cleanup() {
  local p
  for p in "${PIDS_TO_CLEAN[@]+"${PIDS_TO_CLEAN[@]}"}"; do
    [ -n "$p" ] && kill -TERM "$p" 2>/dev/null || true
    [ -n "$p" ] && kill -KILL "$p" 2>/dev/null || true
  done
  rm -rf "$TMP"
}
trap cleanup EXIT

PASS=0
FAIL=0
ok()  { echo "  ok - $1"; PASS=$((PASS + 1)); }
no_() { echo "  FAIL - $1"; FAIL=$((FAIL + 1)); }
assert()     { if [ "$2" = "0" ]; then ok "$1"; else no_ "$1"; fi; }
assert_not() { if [ "$2" != "0" ]; then ok "$1"; else no_ "$1"; fi; }

# Isolated fake toolchain on PATH: stub lsof so host daemons on any port are
# never visible; stub mix/cargo/elixir/erl/curl so tests are instant and offline.
FAKEBIN="$TMP/fakebin"
mkdir -p "$FAKEBIN"

cat > "$FAKEBIN/lsof" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF

cat > "$FAKEBIN/elixir" <<'EOF'
#!/usr/bin/env bash
echo "Elixir 1.18.3 (compiled with Erlang/OTP 27)"
EOF

cat > "$FAKEBIN/erl" <<'EOF'
#!/usr/bin/env bash
echo "27"
EOF

cat > "$FAKEBIN/curl" <<'EOF'
#!/usr/bin/env bash
exit 22
EOF

cat > "$FAKEBIN/cargo" <<'EOF'
#!/usr/bin/env bash
if [ -n "${OSA_TEST_CARGO_LOG:-}" ]; then
  echo "$*" >> "$OSA_TEST_CARGO_LOG"
fi
if [ -n "${OSA_TEST_TUI_BIN:-}" ] && [ -n "${OSA_TEST_TREE:-}" ]; then
  mkdir -p "$(dirname "$OSA_TEST_TUI_BIN")"
  ver="$(cat "$OSA_TEST_TREE/VERSION" 2>/dev/null || echo 1.0.0)"
  cat > "$OSA_TEST_TUI_BIN" <<TUI
#!/usr/bin/env bash
case "\${1:-}" in --version) echo "osagent v${ver}"; exit 0 ;; esac
echo "TUI-LAUNCHED v${ver} ARGS:[\$*]"
TUI
  chmod +x "$OSA_TEST_TUI_BIN"
fi
exit 0
EOF

# Fake mix: records every invocation, and simulates real Elixir compiler failure
# if lib/optimal_system_agent/onboarding.ex contains git conflict markers.
cat > "$FAKEBIN/mix" <<'EOF'
#!/usr/bin/env bash
if [ -n "${OSA_TEST_MIX_LOG:-}" ]; then
  echo "$*" >> "$OSA_TEST_MIX_LOG"
fi
if [ -f "lib/optimal_system_agent/onboarding.ex" ] && grep -qE '^(<<<<<<< |>>>>>>> )' "lib/optimal_system_agent/onboarding.ex"; then
  echo "== Compilation error in file lib/optimal_system_agent/onboarding.ex ==" >&2
  echo "** (SyntaxError) invalid syntax found on lib/optimal_system_agent/onboarding.ex:2:1:" >&2
  echo "    error: found an unexpected version control marker, please resolve the conflicts: <<<<<<< Updated upstream" >&2
  exit 1
fi
case "${1:-}" in
  osa.serve)
    exit 1
    ;;
  *)
    exit 0
    ;;
esac
EOF

chmod +x "$FAKEBIN/lsof" "$FAKEBIN/elixir" "$FAKEBIN/erl" "$FAKEBIN/curl" "$FAKEBIN/cargo" "$FAKEBIN/mix"

# Portable PTY runner via python3 for testing interactive prompts cleanly.
run_with_pty() {
  local input="$1"; shift
  python3 - "$input" "$@" <<'PY'
import os, pty, select, subprocess, sys, time

send_text = sys.argv[1]
cmd = sys.argv[2:]
master, slave = pty.openpty()
proc = subprocess.Popen(cmd, stdin=slave, stdout=slave, stderr=slave, close_fds=True)
os.close(slave)

out = bytearray()
sent = False
deadline = time.time() + 30.0
while time.time() < deadline:
    r, _, _ = select.select([master], [], [], 0.2)
    if r:
        try:
            chunk = os.read(master, 4096)
            if not chunk:
                break
            out.extend(chunk)
            if not sent and (b"Type 'discard'" in out or b"[y/N]" in out):
                os.write(master, send_text.encode())
                sent = True
        except OSError:
            break
    if proc.poll() is not None:
        while True:
            r2, _, _ = select.select([master], [], [], 0.05)
            if not r2:
                break
            try:
                chunk = os.read(master, 4096)
                if not chunk:
                    break
                out.extend(chunk)
            except OSError:
                break
        break

os.close(master)
if proc.poll() is None:
    proc.kill()
    proc.wait()
sys.stdout.buffer.write(out)
sys.exit(proc.returncode)
PY
}

# Plant a fake TUI binary in a checkout (under gitignored priv/rust/tui/target/release).
plant_fake_tui() {
  local dir="$1"
  mkdir -p "$dir/priv/rust/tui/target/release"
  cat > "$dir/priv/rust/tui/target/release/osagent" <<'TUI'
#!/usr/bin/env bash
here="$(cd "$(dirname "$0")/../../../../.." && pwd)"
case "${1:-}" in --version) echo "osagent v$(cat "$here/VERSION")"; exit 0 ;; esac
echo "TUI-LAUNCHED v$(cat "$here/VERSION") ARGS:[$*]"
TUI
  chmod +x "$dir/priv/rust/tui/target/release/osagent"
}

# Build a throwaway git repo at $1 with version $2 and an onboarding.ex file.
make_repo() {
  local dir="$1" ver="$2"
  mkdir -p "$dir/bin" "$dir/lib/optimal_system_agent" "$dir/priv/rust/tui" "$dir/_build" "$dir/deps"
  cat > "$dir/.gitignore" <<'GI'
_build/
deps/
priv/rust/tui/target/
GI
  cp "$REPO_ROOT/bin/osa" "$dir/bin/osa"
  cp "$REPO_ROOT/bin/osa-update" "$dir/bin/osa-update"
  chmod +x "$dir/bin/osa" "$dir/bin/osa-update"
  echo "defmodule Mixfile do end" > "$dir/mix.exs"
  echo "$ver" > "$dir/VERSION"
  cat > "$dir/priv/rust/tui/Cargo.toml" <<'TOML'
[package]
name = "osagent"
version = "1.0.0"
TOML
  cat > "$dir/lib/optimal_system_agent/onboarding.ex" <<'EX'
defmodule OptimalSystemAgent.Onboarding do
  def banner, do: "v1-base"
end
EX
  plant_fake_tui "$dir"

  git -C "$dir" init --quiet -b main
  git -C "$dir" config user.email "test@example.com"
  git -C "$dir" config user.name "Test"
  git -C "$dir" add -A
  git -C "$dir" commit --quiet -m "initial v$ver"
}

# Put a clone at $1 into the EXACT customer failure state: unmerged index +
# conflict markers (<<<<<<< Updated upstream) in lib/optimal_system_agent/onboarding.ex.
# When optional $2 (origin repo) is given, the "upstream" commit is made on
# origin and pulled into the clone so HEAD matches origin/main with no diverged
# local commits (matching a real failed `osa update` stash-apply conflict).
break_checkout_with_stash_conflict() {
  local repo="$1" origin="${2:-}"
  cat > "$repo/lib/optimal_system_agent/onboarding.ex" <<'EX'
defmodule OptimalSystemAgent.Onboarding do
  def banner, do: "local-edit"
end
EX
  git -C "$repo" stash push --quiet -m "local-before-conflict"
  if [ -n "$origin" ]; then
    cat > "$origin/lib/optimal_system_agent/onboarding.ex" <<'EX'
defmodule OptimalSystemAgent.Onboarding do
  def banner, do: "upstream-edit"
end
EX
    git -C "$origin" add lib/optimal_system_agent/onboarding.ex
    git -C "$origin" commit --quiet -m "upstream change"
    git -C "$repo" fetch --quiet origin
    git -C "$repo" merge --ff-only --quiet origin/main
  else
    cat > "$repo/lib/optimal_system_agent/onboarding.ex" <<'EX'
defmodule OptimalSystemAgent.Onboarding do
  def banner, do: "upstream-edit"
end
EX
    git -C "$repo" add lib/optimal_system_agent/onboarding.ex
    git -C "$repo" commit --quiet -m "upstream change"
  fi
  git -C "$repo" stash apply >/dev/null 2>&1 || true
}

extract_prebuilt_launcher() {
  awk '
    /^cat > "\$LAUNCHER" <</ { inb = 1; next }
    inb && $0 == "LAUNCHER_EOF" { exit }
    inb { print }
  ' "$REPO_ROOT/scripts/install.sh"
}

echo "== 0. Syntax checks =="
bash -n "$REPO_ROOT/bin/osa"
assert "bin/osa passes bash -n" "$?"
sh -n "$REPO_ROOT/scripts/install.sh"
assert "scripts/install.sh passes sh -n" "$?"
PREBUILT_EXTRACTED="$TMP/extracted-prebuilt-osa"
extract_prebuilt_launcher > "$PREBUILT_EXTRACTED"
bash -n "$PREBUILT_EXTRACTED"
assert "scripts/install.sh generated launcher passes bash -n" "$?"
sh -n "$PREBUILT_EXTRACTED"
assert "scripts/install.sh generated launcher passes sh -n" "$?"

# ---------------------------------------------------------------------------
echo ""
echo "== 1. osa uninstall on a conflicted managed checkout (bin/osa) =="
# ---------------------------------------------------------------------------
C1_HOME="$TMP/c1-home"
C1_OSA="$C1_HOME/.osa"
C1_SYSBIN="$TMP/c1-sysbin"
C1_AGENT="$C1_OSA/agent"
C1_MIX_LOG="$TMP/c1-mix.log"
mkdir -p "$C1_HOME/.local/bin" "$C1_SYSBIN" "$C1_OSA/bin" "$C1_OSA/versions/abc123" "$C1_OSA/run" "$C1_OSA/sessions"
make_repo "$C1_AGENT" "1.0.211"
break_checkout_with_stash_conflict "$C1_AGENT"

ln -sf "$C1_AGENT/bin/osa" "$C1_HOME/.local/bin/osa"
ln -sf "$C1_AGENT/bin/osa" "$C1_HOME/.local/bin/osagent"
ln -sf "$C1_AGENT/bin/osa" "$C1_SYSBIN/osa"
cp "$C1_AGENT/bin/osa" "$C1_OSA/bin/osa"
chmod +x "$C1_OSA/bin/osa"
ln -sfn "$C1_OSA/versions/abc123" "$C1_OSA/current"
printf '%s\n' "$C1_AGENT" > "$C1_OSA/project_root"
printf 'OSA_DEFAULT_PROVIDER=anthropic\n' > "$C1_OSA/.env"
printf '{"theme":"dark"}\n' > "$C1_OSA/config.json"
printf '{"id":"s1"}\n' > "$C1_OSA/sessions/s1.json"

# Plant a fake running daemon via pidfile
sleep 60 &
C1_DAEMON_PID=$!
PIDS_TO_CLEAN+=("$C1_DAEMON_PID")
printf '%s\n' "$C1_DAEMON_PID" > "$C1_OSA/run/backend.pid"

# Confirm non-interactive uninstall without --yes refuses safely
OUT="$(HOME="$C1_HOME" OSA_HOME="$C1_OSA" OSA_PORT=19991 OSA_SYSTEM_BIN_DIR="$C1_SYSBIN" \
  OSA_TEST_MIX_LOG="$C1_MIX_LOG" PATH="$FAKEBIN:$PATH" \
  "$C1_HOME/.local/bin/osa" uninstall </dev/null 2>&1)"
RC=$?
assert "non-interactive osa uninstall without --yes exits non-zero" "$([ "$RC" -ne 0 ] && echo 0 || echo 1)"
assert "refusal did not invoke mix" "$([ ! -f "$C1_MIX_LOG" ] && echo 0 || echo 1)"
assert "refusal left managed checkout intact" "$([ -d "$C1_AGENT" ] && echo 0 || echo 1)"

# Now run osa uninstall --yes on the conflicted tree
rm -f "$C1_MIX_LOG"
OUT="$(HOME="$C1_HOME" OSA_HOME="$C1_OSA" OSA_PORT=19991 OSA_SYSTEM_BIN_DIR="$C1_SYSBIN" \
  OSA_TEST_MIX_LOG="$C1_MIX_LOG" PATH="$FAKEBIN:$PATH" \
  "$C1_HOME/.local/bin/osa" uninstall --yes </dev/null 2>&1)"
RC=$?
assert "osa uninstall --yes on conflicted checkout exits 0" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
assert "osa uninstall never invokes mix" "$([ ! -f "$C1_MIX_LOG" ] && echo 0 || echo 1)"
grep -q "Starting OSA backend" <<<"$OUT"
assert_not "osa uninstall never tries to start daemon" $?
grep -q "Backend exited during startup" <<<"$OUT"
assert_not "osa uninstall never prints daemon startup crash" $?
sleep 0.2
kill -0 "$C1_DAEMON_PID" 2>/dev/null
assert_not "osa uninstall stopped the running daemon from pidfile" $?
assert "removed ~/.local/bin/osa" "$([ ! -e "$C1_HOME/.local/bin/osa" ] && [ ! -L "$C1_HOME/.local/bin/osa" ] && echo 0 || echo 1)"
assert "removed ~/.local/bin/osagent" "$([ ! -e "$C1_HOME/.local/bin/osagent" ] && [ ! -L "$C1_HOME/.local/bin/osagent" ] && echo 0 || echo 1)"
assert "removed /usr/local/bin/osa symlink pointing to OSA" "$([ ! -e "$C1_SYSBIN/osa" ] && [ ! -L "$C1_SYSBIN/osa" ] && echo 0 || echo 1)"
assert "removed \$OSA_HOME/bin/osa" "$([ ! -e "$C1_OSA/bin/osa" ] && echo 0 || echo 1)"
assert "removed \$OSA_HOME/current" "$([ ! -L "$C1_OSA/current" ] && echo 0 || echo 1)"
assert "removed \$OSA_HOME/versions" "$([ ! -d "$C1_OSA/versions" ] && echo 0 || echo 1)"
assert "removed \$OSA_HOME/project_root" "$([ ! -f "$C1_OSA/project_root" ] && echo 0 || echo 1)"
assert "removed managed clone under \$OSA_HOME/agent" "$([ ! -d "$C1_AGENT" ] && echo 0 || echo 1)"
assert "preserved \$OSA_HOME/.env by default" "$([ -f "$C1_OSA/.env" ] && echo 0 || echo 1)"
assert "preserved \$OSA_HOME/config.json by default" "$([ -f "$C1_OSA/config.json" ] && echo 0 || echo 1)"
assert "preserved \$OSA_HOME/sessions by default" "$([ -f "$C1_OSA/sessions/s1.json" ] && echo 0 || echo 1)"

# Test dev checkout preservation + non-OSA /usr/local/bin/osa preservation + --purge
echo ""
echo "== 1b. osa uninstall preserves arbitrary dev checkout and non-OSA symlinks; --purge wipes OSA_HOME =="
C1B_HOME="$TMP/c1b-home"
C1B_OSA="$C1B_HOME/.osa"
C1B_SYSBIN="$TMP/c1b-sysbin"
C1B_DEV="$TMP/my-dev-osa-checkout"
mkdir -p "$C1B_HOME/.local/bin" "$C1B_SYSBIN" "$C1B_OSA/sessions"
make_repo "$C1B_DEV" "1.0.211"
ln -sf "$C1B_DEV/bin/osa" "$C1B_HOME/.local/bin/osa"
printf '#!/bin/sh\necho unrelated\n' > "$TMP/unrelated-tool"
chmod +x "$TMP/unrelated-tool"
ln -sf "$TMP/unrelated-tool" "$C1B_SYSBIN/osa"
printf 'OSA_DEFAULT_PROVIDER=openai\n' > "$C1B_OSA/.env"
printf '{"id":"s2"}\n' > "$C1B_OSA/sessions/s2.json"

OUT="$(HOME="$C1B_HOME" OSA_HOME="$C1B_OSA" OSA_PORT=19991 OSA_SYSTEM_BIN_DIR="$C1B_SYSBIN" \
  PATH="$FAKEBIN:$PATH" "$C1B_DEV/bin/osa" uninstall --yes --purge </dev/null 2>&1)"
RC=$?
assert "osa uninstall --yes --purge exits 0" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
assert "arbitrary dev checkout outside managed dir was NOT deleted" "$([ -d "$C1B_DEV" ] && [ -f "$C1B_DEV/mix.exs" ] && echo 0 || echo 1)"
grep -q "$C1B_DEV" <<<"$OUT"
assert "tells user where preserved dev checkout lives" $?
assert "non-OSA symlink in system bin dir was NOT deleted" "$([ -L "$C1B_SYSBIN/osa" ] && echo 0 || echo 1)"
assert "removed ~/.local/bin/osa pointing to dev checkout" "$([ ! -L "$C1B_HOME/.local/bin/osa" ] && echo 0 || echo 1)"
assert "--purge removed \$OSA_HOME completely" "$([ ! -d "$C1B_OSA" ] && echo 0 || echo 1)"

# ---------------------------------------------------------------------------
echo ""
echo "== 2. Pre-boot conflict-marker guard blocks mix/daemon with osa repair guidance =="
# ---------------------------------------------------------------------------
C2_HOME="$TMP/c2-home"
C2_OSA="$C2_HOME/.osa"
C2_REPO="$TMP/c2-repo"
C2_MIX_LOG="$TMP/c2-mix.log"
mkdir -p "$C2_OSA"
printf 'OSA_DEFAULT_PROVIDER=fake\n' > "$C2_OSA/.env"
make_repo "$C2_REPO" "1.0.211"
break_checkout_with_stash_conflict "$C2_REPO"

for subcmd in "setup" "" "doctor" "serve" "auth" "usage" "logout" "run"; do
  rm -f "$C2_MIX_LOG"
  if [ -z "$subcmd" ]; then
    OUT="$(cd "$C2_REPO" && HOME="$C2_HOME" OSA_HOME="$C2_OSA" OSA_PORT=19992 \
      OSA_TEST_MIX_LOG="$C2_MIX_LOG" PATH="$FAKEBIN:$PATH" \
      "$C2_REPO/bin/osa" </dev/null 2>&1)"
  elif [ "$subcmd" = "run" ]; then
    OUT="$(cd "$C2_REPO" && HOME="$C2_HOME" OSA_HOME="$C2_OSA" OSA_PORT=19992 \
      OSA_TEST_MIX_LOG="$C2_MIX_LOG" PATH="$FAKEBIN:$PATH" \
      "$C2_REPO/bin/osa" run "hello" </dev/null 2>&1)"
  else
    OUT="$(cd "$C2_REPO" && HOME="$C2_HOME" OSA_HOME="$C2_OSA" OSA_PORT=19992 \
      OSA_TEST_MIX_LOG="$C2_MIX_LOG" PATH="$FAKEBIN:$PATH" \
      "$C2_REPO/bin/osa" "$subcmd" </dev/null 2>&1)"
  fi
  RC=$?
  label="${subcmd:-<default>}"
  assert "osa $label exits non-zero on conflicted tree" "$([ "$RC" -ne 0 ] && echo 0 || echo 1)"
  assert "osa $label never invoked mix on conflicted tree" "$([ ! -f "$C2_MIX_LOG" ] && echo 0 || echo 1)"
  grep -q "lib/optimal_system_agent/onboarding.ex" <<<"$OUT"
  assert "osa $label names the conflicted file" $?
  grep -q "osa repair" <<<"$OUT"
  assert "osa $label recommends osa repair" $?
  grep -q "SyntaxError" <<<"$OUT"
  assert_not "osa $label never crashes into raw Elixir SyntaxError" $?
done

# version and help must still work cleanly on a conflicted checkout
V_OUT="$(HOME="$C2_HOME" OSA_HOME="$C2_OSA" OSA_PORT=19992 PATH="$FAKEBIN:$PATH" "$C2_REPO/bin/osa" version 2>&1)"
V_RC=$?
H_OUT="$(HOME="$C2_HOME" OSA_HOME="$C2_OSA" OSA_PORT=19992 PATH="$FAKEBIN:$PATH" "$C2_REPO/bin/osa" help 2>&1)"
H_RC=$?
assert "osa version still works on conflicted checkout" "$([ "$V_RC" -eq 0 ] && echo 0 || echo 1)"
assert "osa help still works on conflicted checkout" "$([ "$H_RC" -eq 0 ] && echo 0 || echo 1)"
grep -q "osa repair" <<<"$H_OUT"
assert "osa help documents osa repair" $?
grep -q "osa uninstall" <<<"$H_OUT"
assert "osa help documents osa uninstall" $?

# ---------------------------------------------------------------------------
echo ""
echo "== 3. osa repair heals unmerged/conflicted checkout, saves backup, compiles cleanly =="
# ---------------------------------------------------------------------------
C3_HOME="$TMP/c3-home"
C3_OSA="$C3_HOME/.osa"
C3_ORIGIN="$TMP/c3-origin"
C3_CLONE="$TMP/c3-clone"
C3_MIX_LOG="$TMP/c3-mix.log"
C3_CARGO_LOG="$TMP/c3-cargo.log"
mkdir -p "$C3_OSA/run"
make_repo "$C3_ORIGIN" "1.0.211"
git clone --quiet "$C3_ORIGIN" "$C3_CLONE"
git -C "$C3_CLONE" config user.email "test@example.com"
git -C "$C3_CLONE" config user.name "Test"
mkdir -p "$C3_CLONE/_build" "$C3_CLONE/deps"
break_checkout_with_stash_conflict "$C3_CLONE"
# Remove TUI binary to verify osa repair rebuilds missing TUI too
rm -f "$C3_CLONE/priv/rust/tui/target/release/osagent"

sleep 60 &
C3_DAEMON_PID=$!
PIDS_TO_CLEAN+=("$C3_DAEMON_PID")
printf '%s\n' "$C3_DAEMON_PID" > "$C3_OSA/run/backend.pid"

OUT="$(cd "$C3_CLONE" && HOME="$C3_HOME" OSA_HOME="$C3_OSA" OSA_PORT=19993 \
  OSA_TEST_MIX_LOG="$C3_MIX_LOG" OSA_TEST_CARGO_LOG="$C3_CARGO_LOG" \
  OSA_TEST_TREE="$C3_CLONE" OSA_TEST_TUI_BIN="$C3_CLONE/priv/rust/tui/target/release/osagent" \
  PATH="$FAKEBIN:$PATH" "$C3_CLONE/bin/osa" repair </dev/null 2>&1)"
RC=$?
assert "osa repair exits 0" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
grep -q "OSA checkout repaired and ready." <<<"$OUT"
assert "osa repair prints crisp success message" $?
assert "zero unmerged index entries after repair" "$([ -z "$(git -C "$C3_CLONE" ls-files -u)" ] && echo 0 || echo 1)"
grep -qE '^(<<<<<<< |>>>>>>> )' "$C3_CLONE/lib/optimal_system_agent/onboarding.ex"
assert_not "zero conflict markers remain in onboarding.ex" $?
BACKUP_FILE="$(ls "$C3_OSA/backups"/repair-*.patch 2>/dev/null | head -1 || true)"
assert "backup diff patch written under \$OSA_HOME/backups/repair-*.patch" "$([ -n "$BACKUP_FILE" ] && [ -s "$BACKUP_FILE" ] && echo 0 || echo 1)"
grep -q "local-edit" "$BACKUP_FILE" 2>/dev/null
assert "backup patch preserves the user's dirty diff" $?
grep -q "compile" "$C3_MIX_LOG" 2>/dev/null
assert "osa repair ran mix compile after clearing conflicts" $?
grep -q "build --release" "$C3_CARGO_LOG" 2>/dev/null
assert "osa repair rebuilt missing TUI binary" $?
sleep 0.2
kill -0 "$C3_DAEMON_PID" 2>/dev/null
assert_not "osa repair stopped the running daemon" $?

# Test osa repair --latest advances to origin/main
echo "1.0.212" > "$C3_ORIGIN/VERSION"
cat > "$C3_ORIGIN/lib/optimal_system_agent/onboarding.ex" <<'EX'
defmodule OptimalSystemAgent.Onboarding do
  def banner, do: "v1.0.212-upstream"
end
EX
git -C "$C3_ORIGIN" add -A
git -C "$C3_ORIGIN" commit --quiet -m "release v1.0.212"
# Re-break clone with conflict markers before running repair --latest
printf '<<<<<<< Updated upstream\nbroken\n=======\nlocal\n>>>>>>> Stashed changes\n' > "$C3_CLONE/lib/optimal_system_agent/onboarding.ex"

OUT="$(cd "$C3_CLONE" && HOME="$C3_HOME" OSA_HOME="$C3_OSA" OSA_PORT=19993 \
  OSA_TEST_TREE="$C3_CLONE" OSA_TEST_TUI_BIN="$C3_CLONE/priv/rust/tui/target/release/osagent" \
  PATH="$FAKEBIN:$PATH" "$C3_CLONE/bin/osa" repair --latest </dev/null 2>&1)"
RC=$?
assert "osa repair --latest exits 0" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
assert "osa repair --latest synced to origin/main (v1.0.212)" "$([ "$(cat "$C3_CLONE/VERSION")" = "1.0.212" ] && echo 0 || echo 1)"
grep -q "v1.0.212-upstream" "$C3_CLONE/lib/optimal_system_agent/onboarding.ex"
assert "onboarding.ex has clean upstream v1.0.212 content" $?

# ---------------------------------------------------------------------------
echo ""
echo "== 4. osa update on stash-apply conflict keeps tree clean and preserves named stash =="
# ---------------------------------------------------------------------------
C4_HOME="$TMP/c4-home"
C4_OSA="$C4_HOME/.osa"
C4_ORIGIN="$TMP/c4-origin"
C4_CLONE="$TMP/c4-clone"
mkdir -p "$C4_OSA"
printf 'OSA_DEFAULT_PROVIDER=fake\n' > "$C4_OSA/.env"
make_repo "$C4_ORIGIN" "1.0.100"
git clone --quiet "$C4_ORIGIN" "$C4_CLONE"
git -C "$C4_CLONE" config user.email "test@example.com"
git -C "$C4_CLONE" config user.name "Test"
mkdir -p "$C4_CLONE/_build" "$C4_CLONE/deps"
# Need fake mix that boots a healthy daemon so fallthrough launch exits cleanly
cat > "$FAKEBIN/mix-healthy" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "osa.serve" ]; then
  printf '%s %s\n' "\$\$" "\$(cat "\$OSA_TEST_TREE/VERSION")" > "$TMP/c4-healthy"
  sleep 60 </dev/null >/dev/null 2>&1 &
  sp=\$!
  trap 'kill "\$sp" 2>/dev/null || true; rm -f "$TMP/c4-healthy"; exit 0' TERM INT
  wait "\$sp"
  exit 0
fi
if [ -f "lib/optimal_system_agent/onboarding.ex" ] && grep -qE '^(<<<<<<< |>>>>>>> )' "lib/optimal_system_agent/onboarding.ex"; then
  echo "** (SyntaxError) conflict marker in onboarding.ex" >&2
  exit 1
fi
exit 0
EOF
cat > "$FAKEBIN/curl-healthy" <<EOF
#!/usr/bin/env bash
url=""
for a in "\$@"; do case "\$a" in http*) url="\$a" ;; esac; done
if [[ "\$url" == *"/health" ]] && [ -f "$TMP/c4-healthy" ]; then
  read -r p v < "$TMP/c4-healthy"
  kill -0 "\$p" 2>/dev/null || exit 22
  printf '{"status":"ok","version":"%s"}' "\$v"
  exit 0
fi
exit 22
EOF
C4_BIN="$TMP/c4-bin"
mkdir -p "$C4_BIN"
cp "$FAKEBIN/lsof" "$FAKEBIN/elixir" "$FAKEBIN/erl" "$FAKEBIN/cargo" "$C4_BIN/"
cp "$FAKEBIN/mix-healthy" "$C4_BIN/mix"
cp "$FAKEBIN/curl-healthy" "$C4_BIN/curl"
chmod +x "$C4_BIN/mix" "$C4_BIN/curl"

# Upstream advances to 1.0.101 modifying onboarding.ex
echo "1.0.101" > "$C4_ORIGIN/VERSION"
cat > "$C4_ORIGIN/lib/optimal_system_agent/onboarding.ex" <<'EX'
defmodule OptimalSystemAgent.Onboarding do
  def banner, do: "v1.0.101-upstream"
end
EX
git -C "$C4_ORIGIN" add -A
git -C "$C4_ORIGIN" commit --quiet -m "v1.0.101"

# User makes a conflicting local edit in clone
cat > "$C4_CLONE/lib/optimal_system_agent/onboarding.ex" <<'EX'
defmodule OptimalSystemAgent.Onboarding do
  def banner, do: "my-conflicting-local-edit"
end
EX

OUT="$(cd "$C4_CLONE" && HOME="$C4_HOME" OSA_HOME="$C4_OSA" OSA_PORT=19994 \
  OSA_TEST_TREE="$C4_CLONE" OSA_TEST_TUI_BIN="$C4_CLONE/priv/rust/tui/target/release/osagent" \
  PATH="$C4_BIN:$PATH" "$C4_CLONE/bin/osa" update </dev/null 2>&1)"
RC=$?
# Clean up fake daemon started by fallthrough launch
if [ -f "$C4_OSA/run/backend.pid" ]; then
  p="$(cat "$C4_OSA/run/backend.pid" 2>/dev/null || true)"
  [ -n "$p" ] && { kill -TERM -- "-$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null || true; }
fi
rm -f "$TMP/c4-healthy"

assert "osa update with conflicting stash exits 0 (cleanly updated)" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
assert "checkout updated to v1.0.101" "$([ "$(cat "$C4_CLONE/VERSION")" = "1.0.101" ] && echo 0 || echo 1)"
assert "zero unmerged index entries remain after conflicting update" "$([ -z "$(git -C "$C4_CLONE" ls-files -u)" ] && echo 0 || echo 1)"
grep -qE '^(<<<<<<< |>>>>>>> )' "$C4_CLONE/lib/optimal_system_agent/onboarding.ex"
assert_not "zero conflict markers remain in onboarding.ex after update" $?
grep -q "v1.0.101-upstream" "$C4_CLONE/lib/optimal_system_agent/onboarding.ex"
assert "onboarding.ex has clean upstream v1.0.101 content" $?
STASH_LIST="$(git -C "$C4_CLONE" stash list)"
grep -q "osa-update-" <<<"$STASH_LIST"
assert "named stash osa-update-* is preserved in refs/stash" $?
git -C "$C4_CLONE" stash show -p stash@{0} | grep -q "my-conflicting-local-edit"
assert "preserved stash still contains user's local edit" $?
grep -q "without reapplying" <<<"$OUT"
assert "output informs user update completed cleanly without reapplying conflicting edits" $?
grep -q "stash show -p" <<<"$OUT"
assert "output shows how to inspect the stash with stash show -p" $?

# ---------------------------------------------------------------------------
echo ""
echo "== 5. osa update --discard-local succeeds on an already-conflicted checkout =="
# ---------------------------------------------------------------------------
C5_HOME="$TMP/c5-home"
C5_OSA="$C5_HOME/.osa"
C5_ORIGIN="$TMP/c5-origin"
C5_CLONE="$TMP/c5-clone"
mkdir -p "$C5_OSA"
printf 'OSA_DEFAULT_PROVIDER=fake\n' > "$C5_OSA/.env"
make_repo "$C5_ORIGIN" "1.0.101"
git clone --quiet "$C5_ORIGIN" "$C5_CLONE"
git -C "$C5_CLONE" config user.email "test@example.com"
git -C "$C5_CLONE" config user.name "Test"
mkdir -p "$C5_CLONE/_build" "$C5_CLONE/deps"

# Case 5a: Interactive PTY (typing 'discard') on an already-conflicted checkout
break_checkout_with_stash_conflict "$C5_CLONE" "$C5_ORIGIN"
echo "1.0.102" > "$C5_ORIGIN/VERSION"
cat > "$C5_ORIGIN/lib/optimal_system_agent/onboarding.ex" <<'EX'
defmodule OptimalSystemAgent.Onboarding do
  def banner, do: "v1.0.102-upstream"
end
EX
git -C "$C5_ORIGIN" add -A
git -C "$C5_ORIGIN" commit --quiet -m "v1.0.102"

assert "precondition: clone has unmerged entries before --discard-local" "$([ -n "$(git -C "$C5_CLONE" ls-files -u)" ] && echo 0 || echo 1)"

OUT="$(cd "$C5_CLONE" && HOME="$C5_HOME" OSA_HOME="$C5_OSA" OSA_PORT=19995 \
  OSA_TEST_TREE="$C5_CLONE" OSA_TEST_TUI_BIN="$C5_CLONE/priv/rust/tui/target/release/osagent" \
  PATH="$C4_BIN:$PATH" run_with_pty $'discard\n\n' "$C5_CLONE/bin/osa" update --discard-local 2>&1)"
RC=$?
if [ -f "$C5_OSA/run/backend.pid" ]; then
  p="$(cat "$C5_OSA/run/backend.pid" 2>/dev/null || true)"
  [ -n "$p" ] && { kill -TERM -- "-$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null || true; }
fi
rm -f "$TMP/c4-healthy"

assert "interactive osa update --discard-local on conflicted tree exits 0" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
assert "updated to v1.0.102" "$([ "$(cat "$C5_CLONE/VERSION")" = "1.0.102" ] && echo 0 || echo 1)"
assert "zero unmerged index entries remain" "$([ -z "$(git -C "$C5_CLONE" ls-files -u)" ] && echo 0 || echo 1)"
grep -qE '^(<<<<<<< |>>>>>>> )' "$C5_CLONE/lib/optimal_system_agent/onboarding.ex"
assert_not "zero conflict markers remain after --discard-local" $?
DL_BACKUP="$(ls "$C5_OSA/backups"/discard-local-*.patch 2>/dev/null | head -1 || true)"
assert "backup diff patch written under \$OSA_HOME/backups/discard-local-*.patch" "$([ -n "$DL_BACKUP" ] && [ -s "$DL_BACKUP" ] && echo 0 || echo 1)"

# Case 5b: Non-interactive osa update --discard-local --yes on an already-conflicted checkout
C5B_ORIGIN="$TMP/c5b-origin"
C5B_CLONE="$TMP/c5b-clone"
make_repo "$C5B_ORIGIN" "1.0.102"
git clone --quiet "$C5B_ORIGIN" "$C5B_CLONE"
git -C "$C5B_CLONE" config user.email "test@example.com"
git -C "$C5B_CLONE" config user.name "Test"
mkdir -p "$C5B_CLONE/_build" "$C5B_CLONE/deps"
break_checkout_with_stash_conflict "$C5B_CLONE" "$C5B_ORIGIN"
echo "1.0.103" > "$C5B_ORIGIN/VERSION"
cat > "$C5B_ORIGIN/lib/optimal_system_agent/onboarding.ex" <<'EX'
defmodule OptimalSystemAgent.Onboarding do
  def banner, do: "v1.0.103-upstream"
end
EX
git -C "$C5B_ORIGIN" add -A
git -C "$C5B_ORIGIN" commit --quiet -m "v1.0.103"

OUT="$(cd "$C5B_CLONE" && HOME="$C5_HOME" OSA_HOME="$C5_OSA" OSA_PORT=19995 \
  OSA_TEST_TREE="$C5B_CLONE" OSA_TEST_TUI_BIN="$C5B_CLONE/priv/rust/tui/target/release/osagent" \
  PATH="$C4_BIN:$PATH" "$C5B_CLONE/bin/osa" update --discard-local --yes </dev/null 2>&1)"
RC=$?
if [ -f "$C5_OSA/run/backend.pid" ]; then
  p="$(cat "$C5_OSA/run/backend.pid" 2>/dev/null || true)"
  [ -n "$p" ] && { kill -TERM -- "-$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null || true; }
fi
rm -f "$TMP/c4-healthy"

assert "non-interactive osa update --discard-local --yes on conflicted tree exits 0" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
assert "updated to v1.0.103" "$([ "$(cat "$C5B_CLONE/VERSION")" = "1.0.103" ] && echo 0 || echo 1)"
assert "zero unmerged index entries remain after --discard-local --yes" "$([ -z "$(git -C "$C5B_CLONE" ls-files -u)" ] && echo 0 || echo 1)"

# ---------------------------------------------------------------------------
echo ""
echo "== 6. scripts/install.sh generated launcher: osa uninstall [--purge] [--yes] =="
# ---------------------------------------------------------------------------
C6_HOME="$TMP/c6-home"
C6_OSA="$C6_HOME/.osa"
C6_SYSBIN="$TMP/c6-sysbin"
C6_SERVE_LOG="$TMP/c6-serve.log"
mkdir -p "$C6_HOME/.local/bin" "$C6_SYSBIN" "$C6_OSA/bin" "$C6_OSA/release/bin" "$C6_OSA/run" "$C6_OSA/sessions"
extract_prebuilt_launcher > "$C6_OSA/bin/osa"
chmod +x "$C6_OSA/bin/osa"
cat > "$C6_OSA/release/bin/osagent" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$C6_SERVE_LOG"
exit 1
EOF
chmod +x "$C6_OSA/release/bin/osagent"
printf '#!/usr/bin/env bash\necho "osagent-tui 1.0.211"\n' > "$C6_OSA/bin/osagent-tui"
chmod +x "$C6_OSA/bin/osagent-tui"
printf 'v1.0.211\n' > "$C6_OSA/version"
printf 'full\n' > "$C6_OSA/install_mode"
printf 'OSA_DEFAULT_PROVIDER=anthropic\n' > "$C6_OSA/.env"
printf '{"theme":"dark"}\n' > "$C6_OSA/config.json"
printf '{"id":"pb1"}\n' > "$C6_OSA/sessions/pb1.json"
ln -sf "$C6_OSA/bin/osa" "$C6_HOME/.local/bin/osa"
ln -sf "$C6_OSA/bin/osa" "$C6_SYSBIN/osa"

# Help documents repair and uninstall
PB_HELP="$(HOME="$C6_HOME" OSA_HOME="$C6_OSA" OSA_PORT=19996 PATH="$FAKEBIN:$PATH" "$C6_OSA/bin/osa" help 2>&1)"
grep -q "osa uninstall" <<<"$PB_HELP"
assert "prebuilt launcher help documents osa uninstall" $?
grep -q "osa repair" <<<"$PB_HELP"
assert "prebuilt launcher help documents osa repair" $?

sleep 60 &
C6_DAEMON_PID=$!
PIDS_TO_CLEAN+=("$C6_DAEMON_PID")
printf '%s\n' "$C6_DAEMON_PID" > "$C6_OSA/run/backend.pid"

OUT="$(HOME="$C6_HOME" OSA_HOME="$C6_OSA" OSA_PORT=19996 OSA_SYSTEM_BIN_DIR="$C6_SYSBIN" \
  PATH="$FAKEBIN:$PATH" "$C6_OSA/bin/osa" uninstall --yes </dev/null 2>&1)"
RC=$?
assert "prebuilt osa uninstall --yes exits 0" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
assert "prebuilt osa uninstall never booted release binary" "$([ ! -f "$C6_SERVE_LOG" ] && echo 0 || echo 1)"
sleep 0.2
kill -0 "$C6_DAEMON_PID" 2>/dev/null
assert_not "prebuilt osa uninstall stopped running daemon" $?
assert "removed prebuilt \$OSA_HOME/bin/osa" "$([ ! -e "$C6_OSA/bin/osa" ] && echo 0 || echo 1)"
assert "removed prebuilt \$OSA_HOME/bin/osagent-tui" "$([ ! -e "$C6_OSA/bin/osagent-tui" ] && echo 0 || echo 1)"
assert "removed prebuilt \$OSA_HOME/release" "$([ ! -d "$C6_OSA/release" ] && echo 0 || echo 1)"
assert "removed prebuilt ~/.local/bin/osa" "$([ ! -L "$C6_HOME/.local/bin/osa" ] && echo 0 || echo 1)"
assert "removed prebuilt system symlink" "$([ ! -L "$C6_SYSBIN/osa" ] && echo 0 || echo 1)"
assert "prebuilt uninstall preserved .env" "$([ -f "$C6_OSA/.env" ] && echo 0 || echo 1)"
assert "prebuilt uninstall preserved config.json" "$([ -f "$C6_OSA/config.json" ] && echo 0 || echo 1)"
assert "prebuilt uninstall preserved sessions" "$([ -f "$C6_OSA/sessions/pb1.json" ] && echo 0 || echo 1)"

# Prebuilt uninstall --yes --purge also works even if release binary is already missing
mkdir -p "$C6_OSA/bin"
extract_prebuilt_launcher > "$C6_OSA/bin/osa"
chmod +x "$C6_OSA/bin/osa"
OUT="$(HOME="$C6_HOME" OSA_HOME="$C6_OSA" OSA_PORT=19996 OSA_SYSTEM_BIN_DIR="$C6_SYSBIN" \
  PATH="$FAKEBIN:$PATH" "$C6_OSA/bin/osa" uninstall --yes --purge </dev/null 2>&1)"
RC=$?
assert "prebuilt osa uninstall --yes --purge works with missing release bin" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
assert "prebuilt --purge removed \$OSA_HOME completely" "$([ ! -d "$C6_OSA" ] && echo 0 || echo 1)"

# ---------------------------------------------------------------------------
echo ""
echo "== 7. Valid TUI launch verbs and flags still pass through cleanly =="
# ---------------------------------------------------------------------------
C7_HOME="$TMP/c7-home"
C7_OSA="$C7_HOME/.osa"
C7_REPO="$TMP/c7-repo"
mkdir -p "$C7_OSA"
printf 'OSA_DEFAULT_PROVIDER=fake\n' > "$C7_OSA/.env"
make_repo "$C7_REPO" "1.0.211"

run_launch_args() {
  local out rc
  out="$(cd "$C7_REPO" && HOME="$C7_HOME" OSA_HOME="$C7_OSA" OSA_PORT=19997 \
    OSA_TEST_TREE="$C7_REPO" PATH="$C4_BIN:$PATH" "$C7_REPO/bin/osa" "$@" </dev/null 2>&1)"
  rc=$?
  if [ -f "$C7_OSA/run/backend.pid" ]; then
    local p
    p="$(cat "$C7_OSA/run/backend.pid" 2>/dev/null || true)"
    [ -n "$p" ] && { kill -TERM -- "-$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null || true; }
  fi
  rm -f "$TMP/c4-healthy"
  printf '%s' "$out"
  return "$rc"
}

L_OUT="$(run_launch_args --overdrive)"; L_RC=$?
assert "osa --overdrive exits 0" "$([ "$L_RC" -eq 0 ] && echo 0 || echo 1)"
grep -q "ARGS:\[--overdrive\]" <<<"$L_OUT"
assert "osa --overdrive forwards --overdrive to TUI" $?

L_OUT="$(run_launch_args -m test-model)"; L_RC=$?
assert "osa -m test-model exits 0" "$([ "$L_RC" -eq 0 ] && echo 0 || echo 1)"
grep -q "ARGS:\[-m test-model\]" <<<"$L_OUT"
assert "osa -m test-model forwards -m test-model to TUI" $?

L_OUT="$(run_launch_args overdrive)"; L_RC=$?
assert "osa overdrive exits 0" "$([ "$L_RC" -eq 0 ] && echo 0 || echo 1)"
grep -q "ARGS:\[--overdrive\]" <<<"$L_OUT"
assert "osa overdrive translates to --overdrive" $?

L_OUT="$(run_launch_args continue)"; L_RC=$?
assert "osa continue exits 0" "$([ "$L_RC" -eq 0 ] && echo 0 || echo 1)"
grep -q "ARGS:\[--continue\]" <<<"$L_OUT"
assert "osa continue translates to --continue" $?

L_OUT="$(run_launch_args resume sess-42)"; L_RC=$?
assert "osa resume sess-42 exits 0" "$([ "$L_RC" -eq 0 ] && echo 0 || echo 1)"
grep -q "ARGS:\[--resume sess-42\]" <<<"$L_OUT"
assert "osa resume sess-42 translates to --resume sess-42" $?

echo ""
echo "== $PASS passed, $FAIL failed =="
[ "$FAIL" -eq 0 ]
