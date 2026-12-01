---
paths:
  - "**/*_test.go"
  - "**/*_test.py"
  - "**/test_*.py"
  - "**/*_test.sh"
  - "**/*.test.ts"
  - "**/*.spec.ts"
  - "**/tests/**"
  - "**/testdata/**"
---
# Testing

- A test that stays green when its subject is deleted is theater. Assert against a
  literal or an independently derived value, never a copy of the implementation.
- A guard is proven only by a fixture it flips: mutate or delete the guard and
  watch the test go red, asserting the exact message, not a prefix.
- Mock at most one layer; use real implementations inside the boundary.
- Red, Green, Refactor. When a test fails, fix the code unless the test is wrong.
