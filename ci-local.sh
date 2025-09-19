#!/usr/bin/env bash
set -euo pipefail

# =========================
# Config (override via ENV)
# =========================
REMOTE="${REMOTE:-origin2}"        # your default remote
BASE="${BASE:-master}"             # your default base branch
FIX="ci-fix/local"

OLLAMA_HOST="${OLLAMA_HOST:-http://localhost:11434}"
OLLAMA_MODEL="${OLLAMA_MODEL:-deepseek-coder}"
TEMPERATURE="${TEMPERATURE:-0}"

MAX_FILE_BYTES="${MAX_FILE_BYTES:-60000}"
MAX_TOTAL_FILES="${MAX_TOTAL_FILES:-60}"

STASH="${STASH:-0}"                # STASH=1 to auto-stash dirty tree

# =========================
# Helpers
# =========================
log() { printf "\n[%s] %s\n" "$(date -u +%H:%M:%S)" "$*"; }
need() { command -v "$1" >/dev/null 2>&1 || { echo "Missing dependency: $1"; exit 1; }; }
spinner() {
  local pid="$1"; shift
  local msg="$*"
  local sp='|/-\'
  local i=0
  printf "%s " "$msg"
  while kill -0 "$pid" 2>/dev/null; do
    i=$(( (i+1) %4 ))
    printf "\r%s %s" "$msg" "${sp:$i:1}"
    sleep 0.2
  done
  printf "\r%s ✓\n" "$msg"
}
commits_ahead() {
  if git rev-parse --verify "$REMOTE/$BASE" >/dev/null 2>&1; then
    git rev-list --left-right --count "$REMOTE/$BASE"...HEAD | awk '{print $2}'
  else
    echo 0
  fi
}

# =========================
# Preflight
# =========================
need git; need jq; need curl; need gh; need npm; need node
test -d .git || { echo "Run from repository root (where .git lives)."; exit 1; }

log "Fetching remote: $REMOTE"
git fetch "$REMOTE" --prune || { echo "Remote '$REMOTE' not found."; exit 1; }

if ! git ls-remote --heads "$REMOTE" "$BASE" | grep -q .; then
  DETECTED="$(git ls-remote --symref "$REMOTE" HEAD | awk '/^ref:/ { sub("refs/heads/","",$2); print $2; exit }')"
  [ -n "$DETECTED" ] && BASE="$DETECTED"
fi
log "Using base branch: $BASE"

REMOTE_URL="$(git config --get remote.$REMOTE.url)"
if [[ "$REMOTE_URL" =~ ^https?://([^/]+)/([^/]+)/([^/.]+)(\.git)?$ ]]; then
  GH_REPO="${BASH_REMATCH[2]}/${BASH_REMATCH[3]}"
elif [[ "$REMOTE_URL" =~ ^git@([^:]+):([^/]+)/([^/.]+)(\.git)?$ ]]; then
  GH_REPO="${BASH_REMATCH[2]}/${BASH_REMATCH[3]}"
else
  echo "Cannot parse remote URL: $REMOTE_URL"; exit 1
fi
log "GitHub repo: $GH_REPO"

# Clean working tree (or auto-stash)
if ! git diff --quiet || ! git diff --cached --quiet; then
  if [ "$STASH" = "1" ]; then
    log "Working tree dirty → auto-stashing (STASH=1)"
    git stash push -u -m "ci-local.sh auto-stash" >/dev/null
  else
    echo "Working tree has uncommitted changes. Commit/stash or run STASH=1 ./ci-local.sh"; exit 1
  fi
fi

# =========================
# Branch & deps
# =========================
log "Creating branch: $FIX (from $REMOTE/$BASE)"
git checkout -B "$FIX"

log "Installing deps: npm ci"
cd deployment-system/app/backend/
npm ci

mkdir -p .jenkins/ctx .jenkins/files

# =========================
# FIRST TEST RUN (gate)
# =========================
log "Running tests (JSON + JUnit)"
TEST_STATUS=0
( JUNIT=1 npx jest --json --outputFile .jenkins/jest.json --testLocationInResults --runInBand | tee build.log ) || TEST_STATUS=$?

cp -f build.log .jenkins/ctx/ 2>/dev/null || true
cp -f .jenkins/jest.json .jenkins/ctx/ 2>/dev/null || true
find . \( -name "junit*.xml" -o -name "junit.xml" -o -path "./test-results/*.xml" \) -type f \
  | head -n 20 | xargs -I{} cp {} .jenkins/ctx/ 2>/dev/null || true

if [ "$TEST_STATUS" -eq 0 ]; then
  log "✅ Tests PASSED on first run — per your policy, NO PR will be created."
  exit 0
fi
log "❌ Tests FAILED — collecting context and requesting a patch from the LLM."

# =========================
# Build context (tests + imports + stacktrace + recent edits)
# =========================
declare -A SEEN; CTX_COUNT=0; : > .jenkins/files/_list.txt
add_file() {
  local f="$1"
  [ -f "$f" ] || return 0
  local key; key="$(realpath --relative-to=. "$f" 2>/dev/null || echo "$f")"
  [ -n "${SEEN[$key]:-}" ] && return 0
  [ "$CTX_COUNT" -ge "$MAX_TOTAL_FILES" ] && return 0
  SEEN[$key]=1; CTX_COUNT=$((CTX_COUNT+1))
  local out=".jenkins/files/$(echo "$key" | tr '/' '__')"
  head -c "$MAX_FILE_BYTES" "$f" > "$out"
  echo "$key" >> .jenkins/files/_list.txt
  log "Context +file: $key (<=${MAX_FILE_BYTES}B)"
}

# 1) failing test files
FAIL_TESTS=$(jq -r '.testResults[] | select(.status=="failed") | .name' .jenkins/jest.json | sort -u)
for f in $FAIL_TESTS; do add_file "$f"; done

# 2) stacktrace paths
jq -r '
  .testResults[] | select(.status=="failed") |
  (.message // "") + "\n" +
  ([.assertionResults[]?.failureMessages[]?] | join("\n"))
' .jenkins/jest.json \
  | LC_ALL=C grep -Eo '([[:alnum:]_.\/-]+)\.(ts|tsx|js|jsx|mjs|cjs)' \
  | sed 's#^\./##' | sort -u \
  | while read -r p; do [ -f "$p" ] && add_file "$p"; done

# 3) relative imports from failing tests
for tf in $FAIL_TESTS; do
  LC_ALL=C grep -Eo "from[[:space:]]+['\"][.]{1,2}/[^'\"]+['\"]|require\([[:space:]]*['\"][.]{1,2}/[^'\"]+['\"][[:space:]]*\)" "$tf" 2>/dev/null \
    | sed -E "s/.*from[[:space:]]+['\"]([^'\"]+)['\"].*/\1/; s/.*require\([[:space:]]*['\"]([^'\"]+)['\"][[:space:]]*\).*/\1/" \
    | sort -u \
    | while read -r rel; do
        d="$(dirname "$tf")"
        for ext in ts tsx js jsx mjs cjs; do
          cand="$d/$rel.$ext"; idx="$d/$rel/index.$ext"
          if [ -f "$cand" ]; then add_file "$cand"; break; fi
          if [ -f "$idx"  ]; then add_file "$idx";  break; fi
        done
      done
done

# 4) non-relative imports via tsconfig.paths
if [ -f tsconfig.json ]; then
  log "Resolving non-relative imports using tsconfig.json"
  for tf in $FAIL_TESTS; do
    LC_ALL=C grep -Eo "from[[:space:]]+['\"][^./][^'\"]*['\"]|require\([[:space:]]*['\"][^./][^'\"]*['\"][[:space:]]*\)" "$tf" 2>/dev/null \
      | sed -E "s/.*from[[:space:]]+['\"]([^'\"]+)['\"].*/\1/; s/.*require\([[:space:]]*['\"]([^'\"]+)['\"][[:space:]]*\).*/\1/" \
      | sort -u \
      | while read -r spec; do
          node -e '
            const fs=require("fs"), path=require("path");
            const spec=process.argv[2];
            const exts=[".ts",".tsx",".js",".jsx",".mjs",".cjs"];
            let baseDir=process.cwd(), baseUrl=".", paths={};
            try {
              const ts=JSON.parse(fs.readFileSync("tsconfig.json","utf8"));
              const co=ts.compilerOptions||{};
              baseUrl=co.baseUrl||".";
              paths=co.paths||{};
            } catch(_){}
            function fromPaths(spec){
              const out=[];
              for (const [k,arr] of Object.entries(paths)) {
                const star=k.indexOf("*");
                if (star>=0){
                  const pre=k.slice(0,star), suf=k.slice(star+1);
                  if (spec.startsWith(pre) && spec.endsWith(suf)){
                    const mid=spec.slice(pre.length, spec.length - suf.length);
                    for (const ptn of arr) out.push(path.resolve(baseDir, baseUrl, ptn.replace("*", mid)));
                  }
                } else if (spec===k) {
                  for (const ptn of arr) out.push(path.resolve(baseDir, baseUrl, ptn));
                }
              }
              return out;
            }
            let cands=fromPaths(spec);
            if (cands.length===0) cands.push(path.resolve(baseDir, baseUrl, spec));
            const found=new Set();
            for (const c of cands){
              if (fs.existsSync(c) && fs.statSync(c).isFile()) found.add(c);
              for (const e of exts){
                const f=c+e; if (fs.existsSync(f) && fs.statSync(f).isFile()) found.add(f);
                const idx=path.join(c, "index"+e); if (fs.existsSync(idx) && fs.statSync(idx).isFile()) found.add(idx);
              }
            }
            for (const f of found) console.log(path.relative(baseDir, f));
          ' "$spec" \
          | while read -r resolved; do [ -f "$resolved" ] && add_file "$resolved"; done
        done
  done
else
  log "No tsconfig.json found; skipping alias resolution."
fi

# 5) recently edited vs base
if git rev-parse --verify "$REMOTE/$BASE" >/dev/null 2>&1; then
  git diff --name-only "$REMOTE/$BASE"...HEAD \
    | LC_ALL=C grep -E '\.(ts|tsx|js|jsx|mjs|cjs)$' \
    | head -n 50 \
    | while read -r f; do add_file "$f"; done
fi

log "Files collected for context: $CTX_COUNT"

# =========================
# CONTEXT.md
# =========================
log "Building CONTEXT.md"
{
  echo "# CONTEXT"
  echo
  echo "## Failing test suites (Jest)"; jq -r '.testResults[] | select(.status=="failed") | "- " + .name' .jenkins/jest.json
  echo
  echo "## Failed test names"; jq -r '.testResults[] | select(.status=="failed") | .assertionResults[]? | select(.status=="failed") | "- " + (.fullName // .title)' .jenkins/jest.json
  echo
  echo "## Message (truncated)"; jq -r '.testResults[] | select(.status=="failed") | (.message // "")' .jenkins/jest.json | head -n 160
  echo
  echo "## build.log (last 240 lines)"; echo '```'; tail -n 240 build.log || true; echo '```'
  echo
  echo "## Included files ($CTX_COUNT / max=$MAX_TOTAL_FILES)"; cat .jenkins/files/_list.txt 2>/dev/null || true; echo
  for f in $(cat .jenkins/files/_list.txt 2>/dev/null || true); do
    echo "### FILE: $f"; echo '```'; cat ".jenkins/files/$(echo "$f" | tr '/' '__')" || true; echo '```'; echo
  done
} > .jenkins/CONTEXT.md

# =========================
# LLM prompt (chat-first, generate-fallback)
# =========================
SYSTEM_PROMPT="You are a senior Node.js/TypeScript CI agent. Fix failing unit tests with minimal, correct code changes."
USER_PROMPT=$(
  cat <<'EOF'
You must:
- Read FAILING TEST FILES and their IMPORTED modules (relative and tsconfig.paths resolved).
- Identify the ROOT CAUSE precisely from the provided context (tests + stack traces).
- Produce a VALID unified diff that FIXES the tests by editing only the files listed under 'Included files'.

STRICT OUTPUT FORMAT:
<ROOT_CAUSE>
- 3–6 bullet points explaining what broke and why (reference lines/files).
</ROOT_CAUSE>

<PATCH>
diff --git a/...
... (valid unified diff for EVERY file you change)
</PATCH>

<VERIFY>
- exact local commands to confirm the fix (e.g., npm ci, npm test)
</VERIFY>

Context (truncated below):
EOF
)
USER_PROMPT="$USER_PROMPT

$(cat .jenkins/CONTEXT.md)
"

log "Preparing chat payload"
CHAT_REQ=$(jq -n \
  --arg model "$OLLAMA_MODEL" \
  --arg sys "$SYSTEM_PROMPT" \
  --arg usr "$USER_PROMPT" \
  --argjson options "{\"temperature\": $TEMPERATURE, \"num_ctx\": 16384, \"top_p\": 0.9}" \
'{
  model: $model,
  messages: [
    {role:"system", content:$sys},
    {role:"user",   content:$usr}
  ],
  options: $options,
  stream: false
}')
echo "$CHAT_REQ" > .jenkins/chat_req.json

log "Calling /api/chat (DeepSeek via Ollama)"
( curl -sS -X POST "$OLLAMA_HOST/api/chat" -H "Content-Type: application/json" -d @.jenkins/chat_req.json > .jenkins/llm_raw.json ) &
CURL_PID=$!
spinner "$CURL_PID" "⏳ LLM thinking"
wait "$CURL_PID" || true

CHAT_CONTENT=$(jq -r '.message.content // empty' .jenkins/llm_raw.json || true)
if [ -n "$CHAT_CONTENT" ]; then
  echo "$CHAT_CONTENT" > .jenkins/llm_report.md
  log "Chat response captured to .jenkins/llm_report.md"
else
  log "Chat response empty; falling back to /api/generate"
  GEN_REQ=$(jq -n \
    --arg model "$OLLAMA_MODEL" \
    --arg prompt "$SYSTEM_PROMPT

$USER_PROMPT" \
    --argjson options "{\"temperature\": $TEMPERATURE, \"num_ctx\": 16384, \"top_p\": 0.9}" \
    '{model:$model, prompt:$prompt, options:$options, stream:false}')
  echo "$GEN_REQ" > .jenkins/generate_req.json
  curl -sS -X POST "$OLLAMA_HOST/api/generate" -H "Content-Type: application/json" -d @.jenkins/generate_req.json > .jenkins/llm_raw.json || true
  jq -r '.response // empty' .jenkins/llm_raw.json > .jenkins/llm_report.md || true
fi

if [ ! -s ".jenkins/llm_report.md" ]; then
  log "LLM report is empty/null; preserving raw JSON into .jenkins/llm_report.md"
  cp -f .jenkins/llm_raw.json .jenkins/llm_report.md || true
fi

log "Preview of LLM report:"
head -n 60 .jenkins/llm_report.md || true

# =========================
# Extract patch & apply
# =========================
log "Extracting unified diff from LLM report"
awk '/<PATCH>/{flag=1; next} /<\/PATCH>/{flag=0} flag' .jenkins/llm_report.md > .jenkins/llm_patch.diff || true
if [ ! -s ".jenkins/llm_patch.diff" ]; then
  awk '/^diff --git /{flag=1} flag{print}' .jenkins/llm_report.md > .jenkins/llm_patch.diff || true
fi

PATCH_APPLIED=0
if [ -s ".jenkins/llm_patch.diff" ]; then
  log "Applying patch (git apply --index --reject)"
  set +e
  git apply --index --reject .jenkins/llm_patch.diff
  APPLY_STATUS=$?
  set -e
  if [ $APPLY_STATUS -eq 0 ] && ! git diff --cached --quiet; then
    git commit -m "ci(local): LLM-suggested patch to fix failing tests"
    PATCH_APPLIED=1
    log "Patch applied and committed."
  else
    log "Patch failed to apply cleanly (status=$APPLY_STATUS) or nothing staged."
  fi
else
  log "No patch found in LLM report."
fi

# =========================
# Re-test (only if patch applied)
# =========================
RETEST_STATUS=1
if [ "$PATCH_APPLIED" -eq 1 ]; then
  log "Re-running tests after patch"
  ( JUNIT=1 npx jest --json --outputFile .jenkins/jest.after.json --testLocationInResults --runInBand | tee -a build.log ) || RETEST_STATUS=$?
  cp -f .jenkins/jest.after.json .jenkins/ctx/ 2>/dev/null || true
  log "Re-test exit code: $RETEST_STATUS"
fi

# =========================
# Push & PR (only if there are commits)
# =========================
AHEAD="$(commits_ahead)"
log "Commits ahead of $REMOTE/$BASE: $AHEAD"

if [ "$AHEAD" -gt 0 ]; then
  log "Pushing branch $FIX to $REMOTE"
  git push -u "$REMOTE" "$FIX"

  # ensure label exists
  set +e
  gh label create "ci:auto-fix" --color "BFDADC" --description "Auto-fix created by CI agent" --repo "$GH_REPO" 2>/dev/null
  set -e

  # PR body (with ROOT CAUSE & VERIFY)
  {
    echo "# Local CI — Unit Test Fix Report"
    echo
    echo "Branch: $FIX (base: $BASE)"
    echo
    echo "## ROOT CAUSE (from model)"
    awk '/<ROOT_CAUSE>/{flag=1; next} /<\/ROOT_CAUSE>/{flag=0} flag' .jenkins/llm_report.md | sed -n '1,80p'
    echo
    if [ -s ".jenkins/llm_patch.diff" ]; then
      echo "## PATCH (excerpt)"
      echo "\\\`\\\`\\\`diff"
      sed -n '1,300p' .jenkins/llm_patch.diff
      echo "\\\`\\\`\\\`"
    fi
    echo
    echo "## VERIFY (from model)"
    awk '/<VERIFY>/{flag=1; next} /<\/VERIFY>/{flag=0} flag' .jenkins/llm_report.md | sed -n '1,80p'
    echo
    echo "## Included files"
    cat .jenkins/files/_list.txt 2>/dev/null || true
  } > .jenkins/last_fix_report.md

  if [ "$PATCH_APPLIED" -eq 1 ] && [ "$RETEST_STATUS" -eq 0 ]; then
    log "Opening PR (normal)"
    gh pr create --repo "$GH_REPO" --base "$BASE" --head "$FIX" \
      --title "Local CI: tests fixed (LLM-assisted)" \
      --body-file .jenkins/last_fix_report.md \
      --label "ci:auto-fix" --draft=false
  else
    log "Opening PR (draft)"
    gh pr create --repo "$GH_REPO" --base "$BASE" --head "$FIX" \
      --title "Local CI: failing tests (LLM report/patch)" \
      --body-file .jenkins/last_fix_report.md \
      --label "ci:auto-fix" --draft=true
  fi
else
  log "No commits produced — NOT opening PR. Inspect .jenkins/llm_raw.json and .jenkins/llm_report.md"
fi

log "Done."
