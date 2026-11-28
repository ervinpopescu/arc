#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
WORKFLOW="$ROOT_DIR/.github/workflows/cleanup-images.yaml"
TEMP_DIR=$(mktemp -d)
trap 'rm -rf "$TEMP_DIR"' EXIT

# Extract the workflow's actual run step and matrix packages rather than
# maintaining a second copy of the deletion algorithm in this test.
python3 - "$WORKFLOW" "$TEMP_DIR" <<'PY'
import pathlib
import sys
import yaml

workflow_path, out_dir = sys.argv[1:]
data = yaml.safe_load(pathlib.Path(workflow_path).read_text(encoding="utf-8"))
job = data["jobs"]["cleanup"]
assert job["if"] == "github.ref == 'refs/heads/main'"
packages = job["strategy"]["matrix"]["package_name"]
assert packages == ["arc-custom-runner", "qtile-custom-runner", "qtile-ci-base"]
(pathlib.Path(out_dir) / "packages.txt").write_text("\n".join(packages) + "\n", encoding="utf-8")
step_script = job["steps"][0]["run"]
(pathlib.Path(out_dir) / "template.sh").write_text(step_script, encoding="utf-8")
PY

FAKE_BIN="$TEMP_DIR/bin"
mkdir -p "$FAKE_BIN"
cat > "$FAKE_BIN/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" != api ]]; then
  echo "unexpected gh invocation" >&2
  exit 2
fi
shift
if printf '%s\n' "$*" | grep -Fq -- '--method DELETE'; then
  id=${*: -1}
  printf 'delete:%s\n' "$id" >> "${GH_LOG:?}"
  case "${GH_MODE:-success}" in
    success) exit 0 ;;
    missing)
      printf 'HTTP/2.0 404 Not Found\r\n{"message":"Version not found"}\n'
      exit 1
      ;;
    auth)
      printf 'HTTP/2.0 401 Unauthorized\r\n{"message":"Bad credentials"}\n'
      exit 1
      ;;
    permission)
      printf 'HTTP/2.0 403 Forbidden\r\n{"message":"not found; reference 404"}\n'
      exit 1
      ;;
    network)
      printf 'Post "https://api.github.com%s": dial tcp: lookup api.github.com: no such host\n' "$id" >&2
      exit 1
      ;;
    mixed)
      printf 'HTTP/2.0 403 Forbidden\r\nHTTP/2.0 404 Not Found\r\n'
      exit 1
      ;;
    multiline)
      printf 'HTTP/2.0 404 Not Found\r\nHTTP/2.0 500 Internal Server Error\r\n'
      exit 1
      ;;
    *) echo "unexpected mode" >&2; exit 2 ;;
  esac
fi
if [[ "${GH_LIST_MODE:-success}" == "fail" ]]; then
  printf 'HTTP/2.0 401 Unauthorized\n{"message":"Bad credentials"}\n' >&2
  exit 1
fi
cat "${GH_VERSIONS:?}"
EOF

recent_ts=$(date -u -d '10 days ago' +%Y-%m-%dT%H:%M:%SZ)
cat > "$TEMP_DIR/versions.json" <<EOF
{"id":1,"created_at":"2000-01-01T00:00:00Z","tags":["ubuntu-26.04"]}
{"id":2,"created_at":"2000-01-01T00:00:00Z","tags":["ubuntu-24.04"]}
{"id":3,"created_at":"2000-01-01T00:00:00Z","tags":["fedora-44"]}
{"id":4,"created_at":"2000-01-01T00:00:00Z","tags":["latest"]}
{"id":5,"created_at":"$recent_ts","tags":["feature"]}
{"id":6,"created_at":"2000-01-01T00:00:00Z","tags":["feature","ubuntu-26.04-sha123","not-latest"]}
{"id":7,"created_at":"2000-01-01T00:00:00Z","tags":[]}
EOF
chmod +x "$FAKE_BIN/gh"

render_script() {
  local pkg=$1
  sed "s|\${{ matrix.package_name }}|$pkg|g" "$TEMP_DIR/template.sh" > "$TEMP_DIR/cleanup-$pkg.sh"
}

run_cleanup() {
  local pkg=$1 mode=$2 list_mode=${3:-success}
  render_script "$pkg"
  GH_MODE="$mode" GH_LIST_MODE="$list_mode" GH_LOG="$TEMP_DIR/$pkg-$mode-$list_mode.log" \
    GH_VERSIONS="$TEMP_DIR/versions.json" PATH="$FAKE_BIN:$PATH" \
    bash -eo pipefail "$TEMP_DIR/cleanup-$pkg.sh" \
    >"$TEMP_DIR/$pkg-$mode-$list_mode.out" 2>"$TEMP_DIR/$pkg-$mode-$list_mode.err"
}

while IFS= read -r pkg; do
  run_cleanup "$pkg" success
  grep -Fxq "delete:/user/packages/container/$pkg/versions/6" "$TEMP_DIR/$pkg-success-success.log"
  grep -Fxq "delete:/user/packages/container/$pkg/versions/7" "$TEMP_DIR/$pkg-success-success.log"
  [[ "$(wc -l < "$TEMP_DIR/$pkg-success-success.log")" -eq 2 ]]
  for protected in 1 2 3 4 5; do
    if grep -Fq "/versions/$protected" "$TEMP_DIR/$pkg-success-success.log"; then
      exit 1
    fi
  done
done < "$TEMP_DIR/packages.txt"

run_cleanup arc-custom-runner missing
[[ ! -s "$TEMP_DIR/arc-custom-runner-missing-success.err" ]]
grep -Fxq 'delete:/user/packages/container/arc-custom-runner/versions/6' "$TEMP_DIR/arc-custom-runner-missing-success.log"
grep -Fxq 'delete:/user/packages/container/arc-custom-runner/versions/7' "$TEMP_DIR/arc-custom-runner-missing-success.log"

for mode in auth permission network mixed multiline; do
  if run_cleanup arc-custom-runner "$mode"; then
    echo "cleanup workflow accepted a $mode deletion error" >&2
    exit 1
  fi
done

if run_cleanup arc-custom-runner success fail; then
  echo "cleanup workflow ignored a version listing failure" >&2
  exit 1
fi

echo "Cleanup workflow behavior checks passed."
