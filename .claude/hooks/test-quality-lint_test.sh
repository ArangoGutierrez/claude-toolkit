#!/bin/bash
# test-quality-lint_test.sh - harness for test-quality-lint.sh.
# The hook flags theater tests at write-time. The false positives fixed so
# far are guarded here. On the Go side, besides sections 3 and 4:
#   1a. siblings that export NOTHING sent it into an always-flag branch;
#   1b. a fixed 50-line scan window missed assertions below a long table.
# On the TS/JS side, besides section 5:
#   2a. multi-dot spec stems (Foo.i18n.spec.tsx -> stem "Foo.i18n") can never
#       match a real import path, since the trailing segment describes what
#       the spec covers, not the module name;
#   2b. dynamic `await import('...')` (vi.mock-style) wasn't recognized as an
#       import of the module under test, only static `from`/`require` were;
#   2c. a fixed 60-line assertion scan window missed asserts past line 60 in
#       long integration-style it() blocks.
# Guard-survival cases prove the real theater checks still fire. Subject is
# resolved SCRIPT_DIR-relative (not $HOME) so worktree TDD exercises the edit.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOK="$SCRIPT_DIR/test-quality-lint.sh"
WORK="${TMPDIR:-/tmp}/tql-test.$$"; mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT
FAILED=0

# The hook reads the file from DISK and infers the package dir from its path,
# so each fixture lives in its own directory with its intended siblings.
run() { # <file_path> -> RC, CAP
    local fp="$1" input
    input=$(jq -nc --arg fp "$fp" '{tool_name:"Edit",tool_input:{file_path:$fp}}')
    CAP=$(printf '%s' "$input" | "$HOOK" 2>&1); RC=$?
}
expect_block() { if [ "$RC" -ne 2 ]; then echo "FAIL $1: expected exit 2 (block), got $RC. out: $CAP"; FAILED=1; fi; }
expect_allow() { if [ "$RC" -ne 0 ]; then echo "FAIL $1: expected exit 0 (allow), got $RC. out: $CAP"; FAILED=1; fi; }

# --- 1a. Siblings export nothing + a legitimate test -> must ALLOW ----------
D="$WORK/noexport"; mkdir -p "$D"
cat > "$D/provider.go" <<'EOF'
package noexport

func newProvider() *provider { return &provider{v: 42} }

type provider struct{ v int }

func helper() int { return newProvider().v }
EOF
cat > "$D/provider_test.go" <<'EOF'
package noexport

import "testing"

func TestHelper(t *testing.T) {
	got := helper()
	if got != 42 {
		t.Fatalf("want 42 got %d", got)
	}
}
EOF
run "$D/provider_test.go"
expect_allow "1a-noexport-sibling-legit-test-not-flagged"

# --- 1b. Table-driven test, assertion loop below line 50 -> must ALLOW ------
D="$WORK/table"; mkdir -p "$D"
cat > "$D/calc.go" <<'EOF'
package table

func Sum(a, b int) int { return a + b }
EOF
{
    echo "package table"
    echo ""
    echo 'import "testing"'
    echo ""
    echo "func TestSum(t *testing.T) {"
    echo "	cases := []struct{ a, b, want int }{"
    for i in $(seq 1 60); do echo "		{$i, $i, $((i + i))},"; done
    echo "	}"
    echo "	for _, c := range cases {"
    echo "		if got := Sum(c.a, c.b); got != c.want {"
    echo '			t.Errorf("Sum(%d,%d)=%d want %d", c.a, c.b, got, c.want)'
    echo "		}"
    echo "	}"
    echo "}"
} > "$D/calc_test.go"
# Sanity: the assertion really is past line 50 from the func declaration.
FUNC_LN=$(grep -n '^func TestSum' "$D/calc_test.go" | cut -d: -f1)
ASSERT_LN=$(grep -n 'got := Sum' "$D/calc_test.go" | cut -d: -f1)
if [ $((ASSERT_LN - FUNC_LN)) -le 50 ]; then
    echo "FAIL 1b-fixture: assertion only $((ASSERT_LN - FUNC_LN)) lines below func (need >50)"; FAILED=1
fi
run "$D/calc_test.go"
expect_allow "1b-table-assertion-beyond-line-50-not-flagged"

# --- Guard survival: a genuinely assertion-free test -> must STILL BLOCK ----
D="$WORK/noassert"; mkdir -p "$D"
cat > "$D/thing.go" <<'EOF'
package noassert

func Thing() int { return 7 }
EOF
cat > "$D/thing_test.go" <<'EOF'
package noassert

import "testing"

func TestThing(t *testing.T) {
	Thing()
	t.Log("ran but asserts nothing")
}
EOF
run "$D/thing_test.go"
expect_block "guard-no-assertion-test-still-flagged"

# --- Guard survival: siblings DO export but the test references none --------
# (Ensures the 1a fix, skip when there are no exports, does not lobotomize
#  the reference check when there ARE exports.)
D="$WORK/unref"; mkdir -p "$D"
cat > "$D/api.go" <<'EOF'
package unref

func PublicAPI() int { return 3 }

type Widget struct{ N int }
EOF
cat > "$D/api_test.go" <<'EOF'
package unref

import "testing"

func TestLocalMath(t *testing.T) {
	x := 1 + 1
	if x != 2 {
		t.Fatalf("math broken")
	}
}
EOF
run "$D/api_test.go"
expect_block "guard-unreferenced-exported-symbol-still-flagged"


# --- 2a+2b. Multi-dot spec stem + dynamic import -> must ALLOW --------------
D="$WORK/dynimport"; mkdir -p "$D"
cat > "$D/CheckoutForm.i18n.spec.tsx" <<'EOF'
import { describe, it, expect } from 'vitest'

describe('CheckoutForm i18n', () => {
  it('renders localized copy', async () => {
    const { render } = await import('@/components/CheckoutForm')
    const result = render()
    expect(result).toBeDefined()
  })
})
EOF
run "$D/CheckoutForm.i18n.spec.tsx"
expect_allow "2a-2b-multidot-stem-dynamic-import-not-flagged"

# --- 2c. it() block, assertion ~100 lines in (past old 60-line window) -> ALLOW
D="$WORK/longblock"; mkdir -p "$D"
{
    echo "import { sum } from './Calc'"
    echo ""
    echo "describe('sum', () => {"
    echo "  it('adds numbers correctly', () => {"
    echo "    const setup = {}"
    for i in $(seq 1 100); do echo "    // padding line $i pushes the assertion past the old 60-line window"; done
    echo "    const result = sum(2, 3)"
    echo "    expect(result).toBe(5)"
    echo "  })"
    echo "})"
} > "$D/Calc.spec.ts"
cat > "$D/Calc.ts" <<'EOF'
export function sum(a: number, b: number): number {
  return a + b
}
EOF
# Sanity: the assertion really sits between the old (60) and new (150) windows.
ITLN=$(grep -n "it('adds numbers" "$D/Calc.spec.ts" | cut -d: -f1)
ASSERTLN=$(grep -n 'expect(result)' "$D/Calc.spec.ts" | cut -d: -f1)
if [ $((ASSERTLN - ITLN)) -le 60 ] || [ $((ASSERTLN - ITLN)) -gt 150 ]; then
    echo "FAIL 2c-fixture: assertion $((ASSERTLN - ITLN)) lines below it( (need 61-150)"; FAILED=1
fi
run "$D/Calc.spec.ts"
expect_allow "2c-long-it-block-assertion-past-60-within-150-not-flagged"

# --- Guard survival: static-import spec, assertion-less it() -> still BLOCK -
D="$WORK/staticnoassert"; mkdir -p "$D"
cat > "$D/Foo.ts" <<'EOF'
export function Foo(): number {
  return 1
}
EOF
cat > "$D/Foo.spec.ts" <<'EOF'
import { Foo } from './Foo'

describe('Foo', () => {
  it('does something', () => {
    const result = Foo()
    console.log(result)
  })
})
EOF
run "$D/Foo.spec.ts"
expect_block "guard-ts-static-import-assertionless-block-still-flagged"

# --- Guard survival: spec imports an unrelated module -> still BLOCK --------
# (Proves the progressive stem-stripping from 2a doesn't over-loosen into
#  matching against an import that has nothing to do with the module stem.)
D="$WORK/missingimport"; mkdir -p "$D"
cat > "$D/Widget.ts" <<'EOF'
export function Widget(): number {
  return 1
}
EOF
cat > "$D/Widget.spec.ts" <<'EOF'
import { unrelated } from './other'

describe('Widget', () => {
  it('does math', () => {
    const x = 1 + 1
    expect(x).toBe(2)
  })
})
EOF
run "$D/Widget.spec.ts"
expect_block "guard-ts-missing-import-of-module-under-test-still-flagged"

# --- 3. Go tests inside the package may use any package-level name, not only
# the exported functions and types.
expect_msg() { case "$CAP" in *"$2"*) ;; *) echo "FAIL $1: message lacks [$2]. out: $CAP"; FAILED=1 ;; esac; }
gotest() { # <dir> <file> <body-line>...
    local out="$1/$2"; shift 2
    { echo "package p"; echo; echo 'import "testing"'; echo
      echo "func TestSubject(t *testing.T) {"; printf '\t%s\n' "$@"; echo "}"; } > "$out"
}
UNREF="doesn't reference any package-level name from the package under test"

D="$WORK/inpkg"; mkdir -p "$D"
cat > "$D/p.go" <<'EOF'
package p

const Banner = "hi"

var (
	limit = 4
	other = 5
)

type Exported struct{ inner int }

func (e Exported) size() int { return e.inner }

func parse(s string) int { return len(s) + limit }
EOF
cat > "$D/helpers_test.go" <<'EOF'
package p

import "testing"

func stage(t *testing.T) int { t.Helper(); return parse("x") }

func requireStaged(t *testing.T, n int) {
	t.Helper()
	if n != 5 {
		t.Fatalf("got %d", n)
	}
}
EOF
D2="$WORK/helperonly"; mkdir -p "$D2"; cp "$D/p.go" "$D2/p.go"
printf 'package p\n\nfunc twice(n int) int { return n * 2 }\n' > "$D2/helpers_test.go"
run "$D2/helpers_test.go"
expect_allow "3a-helper-file-without-tests"
gotest "$D" func_test.go 'if parse("x") != 5 { t.Fatal("bad") }'
run "$D/func_test.go";   expect_allow "3b-unexported-func"
gotest "$D" const_test.go 'if Banner != "hi" { t.Fatal("bad") }'
run "$D/const_test.go";  expect_allow "3c-exported-const"
gotest "$D" group_test.go 'if other != 5 { t.Fatal("bad") }'
run "$D/group_test.go";  expect_allow "3d-grouped-var"
gotest "$D" method_test.go 'if v := build(); v.size() != 5 { t.Fatal("bad") }'
run "$D/method_test.go"; expect_allow "3e-method"
gotest "$D" helper_test.go 'if stage(t) != 5 { t.Fatal("bad") }'
run "$D/helper_test.go"; expect_allow "3f-helper-from-a-sibling-test-file"

# Guard survival: a name in a comment, in a string, or inside a longer word is
# not a use of the package.
gotest "$D" none_test.go '// parse and limit are covered elsewhere' \
    'if x := "parse"; x != "parse" { t.Fatal("bad") }' 'parseLocal := 1; _ = parseLocal'
run "$D/none_test.go";   expect_block "3g-no-package-name-used"; expect_msg "3g-message" "$UNREF"

# --- 4. Assertions made through a helper that takes t ----------------------
gotest "$D" viahelper_test.go 'requireStaged(t, stage(t))'
run "$D/viahelper_test.go"; expect_allow "4a-assertion-helper"
gotest "$D" logonly_test.go 't.Logf("got %d", stage(t))'
run "$D/logonly_test.go";   expect_block "4b-log-only-still-flagged"
expect_msg "4b-message" "TestSubject (line 5): No assertions found"
gotest "$D" noT_test.go 'requireNothing(1); stage(t)'
run "$D/noT_test.go";       expect_block "4c-require-name-without-t-still-flagged"
# grep -q stops at the first match; under pipefail a long body then made the
# writer die of SIGPIPE, which read as "no assertion". Ten runs, as it is a race.
{ echo "package p"; echo; echo 'import "testing"'; echo; echo "func TestLong(t *testing.T) {"
  echo '	if parse("x") != 5 { t.Fatal("bad") }'
  awk 'BEGIN { for (i = 0; i < 6000; i++) printf "\t_ = %d // padding padding padding\n", i }'
  echo "}"; } > "$D/long_test.go"
for _ in 1 2 3 4 5 6 7 8 9 10; do run "$D/long_test.go"; [ "$RC" -eq 0 ] || break; done
expect_allow "4e-assertion-at-the-top-of-a-long-test"
cat > "$D/main_test.go" <<'EOF'
package p

import (
	"os"
	"testing"
)

func TestMain(m *testing.M) {
	limit = 9
	os.Exit(m.Run())
}
EOF
run "$D/main_test.go";      expect_allow "4d-TestMain-is-not-a-test"

# --- 5. A JS test named after a topic, importing real local modules ---------
D="$WORK/topic/test"; mkdir -p "$D" "$WORK/topic/src"
echo 'exports.load = () => 1' > "$WORK/topic/src/config.js"
cat > "$D/path-patterns.test.js" <<'EOF'
const { load } = require("../src/config.js");
test("loads", () => { assert.equal(load(), 1); });
EOF
run "$D/path-patterns.test.js"; expect_allow "5a-topic-test-importing-local-module"
echo 'exports.match = () => 1' > "$WORK/topic/src/path-patterns.js"
run "$D/path-patterns.test.js"; expect_block "5b-module-of-that-name-exists-but-unused"
rm "$WORK/topic/src/path-patterns.js"
cat > "$D/path-patterns.test.js" <<'EOF'
const assert = require("node:assert");
test("math", () => { assert.equal(1 + 1, 2); });
EOF
run "$D/path-patterns.test.js"; expect_block "5c-no-local-import-at-all"

if [ "$FAILED" -eq 0 ]; then echo "PASS"; else exit 1; fi
