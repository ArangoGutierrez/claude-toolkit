#!/bin/bash
# test-quality-lint.sh - Detect theater test patterns at write-time
# Hook: PostToolUse (matcher: Write|Edit)
#
# Checks test files for:
#   - Tautological assertions (expect(true), assert.Equal(t, x, x))
#   - Zero-assertion test functions
#   - Go tests that use no package-level name from the package under test
#
# Exit 0 = allow (not a test file, or test passes quality check)
# Exit 2 = block (theater test detected)

set -o pipefail

INPUT=$(cat)
FILE_PATH=$(echo "$INPUT" | jq -r '.tool_input.file_path // .tool_input.path // empty')
[ -z "$FILE_PATH" ] && exit 0
[ ! -f "$FILE_PATH" ] && exit 0

# Only check test files
IS_TEST=false
case "$FILE_PATH" in
    *_test.go)          IS_TEST=true ;;
    *.test.ts|*.test.tsx|*.test.js|*.test.jsx) IS_TEST=true ;;
    *.spec.ts|*.spec.tsx|*.spec.js|*.spec.jsx) IS_TEST=true ;;
    */test_*.py)        IS_TEST=true ;;
    test_*.py)          IS_TEST=true ;;
esac
[ "$IS_TEST" = false ] && exit 0

ISSUES=""

# Names a gofmt-formatted Go file declares at package level: functions, methods,
# types, and single or grouped vars and consts.
go_package_names() {
    awk '
        function name(s) { if (match(s, /^[A-Za-z_][A-Za-z0-9_]*/)) print substr(s, RSTART, RLENGTH) }
        /^func /                       { sub(/^func +/, ""); sub(/^\([^)]*\) */, ""); name($0); next }
        /^(type|var|const) *\(/        { group = 1; next }
        /^(type|var|const) +[A-Za-z_]/ { sub(/^[a-z]+ +/, ""); name($0); next }
        /^\)/                          { group = 0; next }
        group && /^\t[A-Za-z_]/        { sub(/^\t/, ""); name($0) }
    ' "$1" 2>/dev/null
}

# --- Go test checks ---
if [[ "$FILE_PATH" == *_test.go ]]; then

    # Tautological assertions
    if grep -n 'assert\.Equal(t, *\([^,]*\), *\1)' "$FILE_PATH" 2>/dev/null; then
        ISSUES="${ISSUES}\n  - Tautological assertion: assert.Equal(t, x, x) — comparing value to itself"
    fi
    if grep -nE '(assert\.True\(t,\s*true\)|assert\.False\(t,\s*false\))' "$FILE_PATH" 2>/dev/null; then
        ISSUES="${ISSUES}\n  - Tautological assertion: assert.True(t, true) or assert.False(t, false)"
    fi

    # Index-based access into list-returning APIs — assumes a stable order the
    # API doesn't guarantee (K8s .Items[N], slice[0] from a Range/List call).
    # Tests that pass on the writer's machine and break under reordering.
    if grep -nE '\.Items\[[0-9]+\]' "$FILE_PATH" 2>/dev/null; then
        ISSUES="${ISSUES}\n  - Index-based access into .Items[N]: list order is not guaranteed. Use a map keyed by Name/UID, or sort before comparison (testify ElementsMatch for sets)."
    fi

    # Test functions with no assertions (only t.Log, t.Logf, or empty)
    # Extract test function bodies and check for assert/require calls
    FUNCS=$(grep -n '^func Test' "$FILE_PATH" | grep -v 'func TestMain(' | sed 's/(.*//' | awk -F: '{print $1 ":" $2}')
    while IFS=: read -r line_num func_name; do
        [ -z "$line_num" ] && continue
        func_name=$(echo "$func_name" | xargs)
        # Get the function body: from the declaration to just before the next
        # top-level func (or EOF). A fixed line window missed assertions that
        # sit below a long table literal (table-driven tests).
        NEXT_FUNC=$(awk -v s="$line_num" 'NR>s && /^func / {print NR; exit}' "$FILE_PATH")
        if [ -n "$NEXT_FUNC" ]; then END_LINE=$((NEXT_FUNC - 1)); else END_LINE=$(wc -l < "$FILE_PATH"); fi
        BODY=$(sed -n "${line_num},${END_LINE}p" "$FILE_PATH")
        # Check if body has any assertion, or hands t to a helper named like one
        # (requireFileContent(t, ...), assertGolden(t, ...)).
        if ! grep -qE '(^|[^A-Za-z0-9_.])(require|assert|expect|check|verify|must|want)[A-Za-z0-9_]*\((t|tb)[,)]' <<< "$BODY" &&
           ! grep -qE '(assert\.|require\.|\.Error\(|\.NoError\(|\.Nil\(|\.NotNil\(|\.Contains\(|\.Equal\(|\.True\(|\.False\(|if .* != |if .* == |t\.Fatal|t\.Errorf)' <<< "$BODY"; then
            ISSUES="${ISSUES}\n  - ${func_name} (line ${line_num}): No assertions found. t.Log() is not a test."
        fi
    done <<< "$FUNCS"

    # A test that uses nothing from its own package. Any package-level name
    # counts, exported or not, since tests inside the package may use them all;
    # so does a name from a sibling test file, whose helper may do the work.
    # Files without a test function (shared helpers, export_test.go) are skipped.
    if grep -qE '^func (Test|Benchmark|Fuzz|Example)' "$FILE_PATH"; then
        PKG_NAMES=""
        for src in "$(dirname "$FILE_PATH")"/*.go; do
            [ -f "$src" ] || continue
            [ "$src" -ef "$FILE_PATH" ] && continue
            PKG_NAMES="$PKG_NAMES
$(go_package_names "$src")"
        done
        # No non-test source in the folder: nothing to compare with.
        HAS_SRC=$(find "$(dirname "$FILE_PATH")" -maxdepth 1 -name '*.go' ! -name '*_test.go' 2>/dev/null | head -1)
        PKG_NAMES=$(printf '%s\n' "$PKG_NAMES" | grep -vE '^(_|init|main|(Test|Benchmark|Fuzz|Example).*)?$' | LC_ALL=C sort -u)
        if [ -n "$HAS_SRC" ] && [ -n "$PKG_NAMES" ]; then
            USED=$(sed -e 's/"[^"]*"//g' -e 's://.*$::' "$FILE_PATH" |
                LC_ALL=C tr -cs 'A-Za-z0-9_' '\n' | LC_ALL=C sort -u |
                LC_ALL=C comm -12 - <(printf '%s\n' "$PKG_NAMES") | head -1)
            if [ -z "$USED" ]; then
                ISSUES="${ISSUES}\n  - Test file doesn't reference any package-level name from the package under test"
            fi
        fi
    fi
fi

# --- TS/JS test checks ---
if [[ "$FILE_PATH" == *.test.* ]] || [[ "$FILE_PATH" == *.spec.* ]]; then
    case "$FILE_PATH" in
        *.ts|*.tsx|*.js|*.jsx)

            # Tautological assertions
            if grep -nE 'expect\(true\)\.toBe\(true\)' "$FILE_PATH" 2>/dev/null; then
                ISSUES="${ISSUES}\n  - Tautological assertion: expect(true).toBe(true)"
            fi
            if grep -nE 'expect\(false\)\.toBe\(false\)' "$FILE_PATH" 2>/dev/null; then
                ISSUES="${ISSUES}\n  - Tautological assertion: expect(false).toBe(false)"
            fi
            if grep -nE 'expect\(1\)\.toBe\(1\)' "$FILE_PATH" 2>/dev/null; then
                ISSUES="${ISSUES}\n  - Tautological assertion: expect(1).toBe(1)"
            fi
            if grep -n 'expect(\([^)]*\))\.toBe(\1)' "$FILE_PATH" 2>/dev/null; then
                ISSUES="${ISSUES}\n  - Tautological assertion: expect(x).toBe(x) — comparing value to itself"
            fi

            # Test blocks with no expect/assert
            # Find it/test blocks and check for assertions
            BLOCKS=$(grep -n '^\s*\(it\|test\)(' "$FILE_PATH" 2>/dev/null | head -30)
            while IFS= read -r block_line; do
                [ -z "$block_line" ] && continue
                LNUM=$(echo "$block_line" | cut -d: -f1)
                LABEL=$(echo "$block_line" | sed "s/^[0-9]*://" | head -c 80)
                # Scan the next 150 lines for assertions. A true end-of-block scan
                # (matching the closing brace at the it(-line's indent) is fragile in
                # POSIX-shell awk given JS/TS brace nesting inside template literals
                # and regexes, so the window is widened instead: 150 lines comfortably
                # covers real integration-style setups (a 100-line-deep assertion was
                # observed missed at the old 60-line window).
                BODY=$(sed -n "${LNUM},$((LNUM + 150))p" "$FILE_PATH" | head -150)
                if ! grep -qE '(expect\(|assert\.|\.toBe|\.toEqual|\.toThrow|\.toHaveBeenCalled|\.rejects|\.resolves|\.toContain|\.toMatch|\.toHaveLength)' <<< "$BODY"; then
                    ISSUES="${ISSUES}\n  - line ${LNUM}: ${LABEL} — no assertions found in test block"
                fi
            done <<< "$BLOCKS"

            # Test file that doesn't import the module under test.
            # Allowed exception: CLI integration tests that exec the compiled
            # binary via execFileSync/spawnSync/spawn pointing into dist/ —
            # they don't import source units; they run the assembled output.
            SRC_NAME=$(basename "$FILE_PATH" | sed -E 's/\.(test|spec)\./\./')
            SRC_MODULE=$(echo "$SRC_NAME" | sed 's/\.[^.]*$//')
            # Multi-dot spec stems (e.g. CheckoutForm.i18n.spec.tsx -> stem
            # "CheckoutForm.i18n") describe what the spec covers, not a real
            # module name: the trailing segment can never appear in an import path.
            # Try the full stem first, then progressively strip trailing .segments
            # (CheckoutForm.i18n -> CheckoutForm) until one matches or
            # no dots remain. Recognize both static `from '...'` imports and dynamic
            # `await import('...')` (vi.mock-style; the opening quote is consumed by
            # either alternative so the following [^'"]* can walk the module path).
            CANDIDATE="$SRC_MODULE"
            IMPORT_FOUND=false
            while true; do
                if grep -qE "(from ['\"]|import\(['\"])[^'\"]*${CANDIDATE}(\.m?[jt]sx?)?['\"]" "$FILE_PATH" 2>/dev/null; then
                    IMPORT_FOUND=true; break
                fi
                if grep -qE "require\(['\"][^'\"]*${CANDIDATE}(\.m?[jt]sx?)?['\"]\)" "$FILE_PATH" 2>/dev/null; then
                    IMPORT_FOUND=true; break
                fi
                case "$CANDIDATE" in
                    *.*) CANDIDATE="${CANDIDATE%.*}" ;;
                    *) break ;;
                esac
            done
            # A test may be named after a topic (path-patterns.test.js) and import
            # other local modules. That is fine unless a module of that name exists.
            if [ "$IMPORT_FOUND" = false ] &&
               grep -qE "(from |import |import\(|require\()['\"](\.{1,2}/|@/|~/)" "$FILE_PATH" 2>/dev/null; then
                TEST_DIR=$(dirname "$FILE_PATH")
                IMPORT_FOUND=true
                for dir in "$TEST_DIR" "$TEST_DIR/.." "$TEST_DIR/../src" "$TEST_DIR/../lib"; do
                    for ext in ts tsx js jsx mjs cjs; do
                        [ -f "$dir/$CANDIDATE.$ext" ] && IMPORT_FOUND=false
                    done
                done
            fi
            if [ "$IMPORT_FOUND" = false ]; then
                if ! grep -qE "(execFileSync|spawnSync|spawn|execSync)\b[^)]*dist/" "$FILE_PATH" 2>/dev/null; then
                    ISSUES="${ISSUES}\n  - Test file doesn't import the module under test (${SRC_MODULE})"
                fi
            fi
            ;;
    esac
fi

# --- Report ---
if [ -n "$ISSUES" ]; then
    echo "TEST QUALITY LINT: Theater test patterns detected in $(basename "$FILE_PATH")" >&2
    echo "" >&2
    echo -e "Issues:$ISSUES" >&2
    echo "" >&2
    echo "Every test MUST:" >&2
    echo "  1. Call the code under test" >&2
    echo "  2. Assert a meaningful property of the result" >&2
    echo "  3. Fail when the implementation is broken" >&2
    echo "" >&2
    echo "Fix these issues before proceeding." >&2
    exit 2
fi

exit 0
