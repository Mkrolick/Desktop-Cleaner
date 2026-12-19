#!/bin/bash
#
# Tests for the Books bucket and the Apple Books hand-off in bin/clean-desktop.sh.
#
#   ./tests/test-books.sh
#
# Nothing here touches your Desktop, ~/Documents/Filed or Apple Books. Each case
# runs the cleaner on a throwaway folder with three stand-ins: one for Claude
# (books are the items named *book*), one for Apple Books (copies what it is
# handed into a fake library folder), and a silent osascript that records
# notifications instead of posting them.

set -u

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLEANER="$REPO_DIR/bin/clean-desktop.sh"
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/desktop-cleaner-test.XXXXXX")" || exit 1
trap 'rm -rf "$ROOT"' EXIT

STUBS="$ROOT/stubs"
mkdir -p "$STUBS"

# Stand-in for `claude -p`. Only the numbered lines after "## Items to classify"
# are items; the prompt's own example above them must be skipped.
cat > "$STUBS/claude" <<'EOF'
#!/bin/bash
prompt="$(cat)"
[ -n "${FAKE_PROMPT_OUT:-}" ] && printf '%s' "$prompt" > "$FAKE_PROMPT_OUT"
printf '%s\n' "$prompt" | awk '
  /^## Items to classify/ { on = 1; next }
  on && /^[0-9]+\. / {
    num = $1; sub(/\.$/, "", num); line = tolower($0)
    if (line ~ /book|\.epub|\.mobi/) b = "Books"
    else if (line ~ /\.pdf/) b = "PDFs"
    else b = "Misc"
    print num, b
  }'
EOF

# Stand-in for Apple Books. Records each file it is handed, then, like the real
# app, imports a copy a little later (FAKE_BOOKS_DELAY seconds) in the
# background. FAKE_BOOKS_MODE=ignore never imports; =fail exits non-zero the way
# `open -a Books` does when Books is missing.
cat > "$STUBS/books" <<'EOF'
#!/bin/bash
printf '%s\n' "$1" >> "$FAKE_BOOKS_CALLS"
case "${FAKE_BOOKS_MODE:-import}" in
  fail) exit 1 ;;
  ignore) exit 0 ;;
esac
( sleep "${FAKE_BOOKS_DELAY:-0}"; cp "$1" "$FAKE_BOOKS_LIB/imported-$(basename "$1")" ) &
exit 0
EOF

# Silent osascript: keep the notification text (the last argument).
cat > "$STUBS/osascript" <<'EOF'
#!/bin/bash
for a in "$@"; do last="$a"; done
printf '%s\n' "${last:-}" >> "$FAKE_NOTES"
EOF
chmod +x "$STUBS"/*

pass=0
fail=0
check() { # check <description> <command...>
  local what="$1"; shift
  if "$@"; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL [$CASE_NAME]: $what"; fi
}
not() { ! "$@"; }

new_case() { # fresh source, destination and fake library
  CASE_NAME="$1"
  CASE="$ROOT/$1"
  mkdir -p "$CASE/src" "$CASE/dest" "$CASE/lib"
  : > "$CASE/calls"
  : > "$CASE/notes"
}

clean() { # clean [VAR=value ...]: run the cleaner on the current case
  env PATH="$STUBS:$PATH" \
    DESKTOP_CLEANER_SRC="$CASE/src" \
    DESKTOP_CLEANER_DEST="$CASE/dest" \
    DESKTOP_CLEANER_CLAUDE="$STUBS/claude" \
    DESKTOP_CLEANER_BOOKS_OPEN="$STUBS/books" \
    DESKTOP_CLEANER_BOOKS_LIBS="$CASE/lib" \
    DESKTOP_CLEANER_BOOKS_WAIT=6 \
    FAKE_BOOKS_LIB="$CASE/lib" \
    FAKE_BOOKS_CALLS="$CASE/calls" \
    FAKE_NOTES="$CASE/notes" \
    FAKE_PROMPT_OUT="$CASE/prompt" \
    "$@" /bin/bash "$CLEANER" > "$CASE/out" 2>&1
  echo $? > "$CASE/code"
}

no_shell_errors() { not grep -q -E "unbound variable|syntax error|command not found|bad substitution" "$CASE/out"; }

# --- a mixed Desktop ---------------------------------------------------------
new_case mixed
printf 'pdf book A' > "$CASE/src/a-book.pdf"
printf 'pdf book Q' > "$CASE/src/My Book (2nd ed).pdf"
printf 'homework' > "$CASE/src/homework.pdf"
printf 'epub' > "$CASE/src/novel-book.epub"
printf 'mobi' > "$CASE/src/old-book.mobi"
printf 'notes' > "$CASE/src/notes.txt"
clean FAKE_BOOKS_DELAY=1
check "exit 0" [ "$(cat "$CASE/code")" = 0 ]
check "no shell errors" no_shell_errors
check "book PDF filed under Books/" [ -f "$CASE/dest/Books/a-book.pdf" ]
check "book with spaces filed under Books/" [ -f "$CASE/dest/Books/My Book (2nd ed).pdf" ]
check "EPUB filed under Books/" [ -f "$CASE/dest/Books/novel-book.epub" ]
check "mobi filed under Books/" [ -f "$CASE/dest/Books/old-book.mobi" ]
check "other PDF stays in PDFs/" [ -f "$CASE/dest/PDFs/homework.pdf" ]
check "book PDF handed to Books" grep -qxF "$CASE/dest/Books/a-book.pdf" "$CASE/calls"
check "book with spaces handed to Books" grep -qxF "$CASE/dest/Books/My Book (2nd ed).pdf" "$CASE/calls"
check "EPUB handed to Books" grep -qxF "$CASE/dest/Books/novel-book.epub" "$CASE/calls"
check "mobi not handed to Books" not grep -q "old-book.mobi" "$CASE/calls"
check "other PDF not handed to Books" not grep -q "homework" "$CASE/calls"
check "report: added" grep -qF "added: a-book.pdf" "$CASE/out"
check "report: added (spaces)" grep -qF "added: My Book (2nd ed).pdf" "$CASE/out"
check "report: EPUB sent" grep -qF "sent (an EPUB can't be checked): novel-book.epub" "$CASE/out"
check "log: added" grep -qF "Added to Apple Books: a-book.pdf" "$CASE/dest/.cleanup-log.txt"
check "log: EPUB sent" grep -qF "Sent to Apple Books (EPUB, unchecked): novel-book.epub" "$CASE/dest/.cleanup-log.txt"
check "notification: added" grep -qF "Added 2 book(s) to Apple Books." "$CASE/notes"
check "notification: sent" grep -qF "Sent 1 e-book(s) to Apple Books." "$CASE/notes"
check "manifest lists the items" grep -qF "a-book.pdf" "$CASE/prompt"

# --- the same book is already in Apple Books ---------------------------------
new_case already
printf 'pdf book A' > "$CASE/src/a-book.pdf"
printf 'pdf book A' > "$CASE/lib/stored-copy.pdf"
clean
check "no shell errors" no_shell_errors
check "still filed" [ -f "$CASE/dest/Books/a-book.pdf" ]
check "not handed over again" not grep -q "a-book" "$CASE/calls"
check "report: already there" grep -qF "already in Books, not added again: a-book.pdf" "$CASE/out"
check "log: already there" grep -qF "Already in Apple Books: a-book.pdf" "$CASE/dest/.cleanup-log.txt"
check "notification says nothing about Books" not grep -q "Books" "$CASE/notes"

# --- a different book of the same size is not a match ------------------------
new_case lookalike
printf 'pdf book A' > "$CASE/src/a-book.pdf"
printf 'pdf book B' > "$CASE/lib/stored-copy.pdf"
clean
check "handed over" grep -qF "$CASE/dest/Books/a-book.pdf" "$CASE/calls"
check "report: added" grep -qF "added: a-book.pdf" "$CASE/out"

# --- Books takes the file but never imports it -------------------------------
new_case ignored
printf 'pdf book A' > "$CASE/src/a-book.pdf"
clean FAKE_BOOKS_MODE=ignore DESKTOP_CLEANER_BOOKS_WAIT=2
check "exit 0 (the move itself worked)" [ "$(cat "$CASE/code")" = 0 ]
check "no shell errors" no_shell_errors
check "still filed" [ -f "$CASE/dest/Books/a-book.pdf" ]
check "report: not confirmed" grep -qF "not confirmed in Books: a-book.pdf" "$CASE/out"
check "report doesn't blame access" not grep -q "Couldn't read Apple Books' library" "$CASE/out"
check "log: not confirmed" grep -qF "Not confirmed in Apple Books (filed in Books/): a-book.pdf" "$CASE/dest/.cleanup-log.txt"
check "notification: not confirmed" grep -qF "1 book(s) not confirmed in Apple Books" "$CASE/notes"

# --- Books isn't there at all ------------------------------------------------
new_case nobooksapp
printf 'pdf book A' > "$CASE/src/a-book.pdf"
start=$SECONDS
clean FAKE_BOOKS_MODE=fail DESKTOP_CLEANER_BOOKS_WAIT=30
check "doesn't wait when open fails" [ $((SECONDS - start)) -lt 15 ]
check "still filed" [ -f "$CASE/dest/Books/a-book.pdf" ]
check "report: not confirmed" grep -qF "not confirmed in Books: a-book.pdf" "$CASE/out"

# --- Books' library can't be read --------------------------------------------
new_case blind
printf 'pdf book A' > "$CASE/src/a-book.pdf"
clean DESKTOP_CLEANER_BOOKS_LIBS="$CASE/no-such-folder" DESKTOP_CLEANER_BOOKS_WAIT=2
check "handed over" grep -qF "$CASE/dest/Books/a-book.pdf" "$CASE/calls"
check "report: not confirmed" grep -qF "not confirmed in Books: a-book.pdf" "$CASE/out"
check "report: explains the access problem" grep -qF "Couldn't read Apple Books' library" "$CASE/out"

# --- Apple Books turned off ---------------------------------------------------
new_case off
printf 'pdf book A' > "$CASE/src/a-book.pdf"
clean DESKTOP_CLEANER_BOOKS_IMPORT=0
check "still filed under Books/" [ -f "$CASE/dest/Books/a-book.pdf" ]
check "nothing handed over" [ ! -s "$CASE/calls" ]
check "no Apple Books section" not grep -q "Apple Books" "$CASE/out"

# --- no books at all -----------------------------------------------------------
new_case nobooks
printf 'notes' > "$CASE/src/notes.txt"
clean
check "exit 0" [ "$(cat "$CASE/code")" = 0 ]
check "no shell errors" no_shell_errors
check "nothing handed over" [ ! -s "$CASE/calls" ]
check "no Apple Books section" not grep -q "Apple Books" "$CASE/out"
check "notification unchanged" grep -qE "^Cleaned up 1 item\(s\) into .*dest\.$" "$CASE/notes"

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
