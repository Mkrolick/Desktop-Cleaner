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

# Stand-in for Spotlight's mdls. A name containing "indexed" has a page count
# and a real title; anything else gets what Spotlight gives a file it hasn't
# indexed yet: no page count, and the file name as its title.
cat > "$STUBS/mdls" <<'EOF'
#!/bin/bash
attr=""; prev=""; file=""
for a in "$@"; do [ "$prev" = "-name" ] && attr="$a"; prev="$a"; file="$a"; done
base="$(basename "$file")"
case "$base:$attr" in
  *indexed*:kMDItemNumberOfPages) printf '160' ;;
  *indexed*:kMDItemTitle) printf 'A Real Title' ;;
  *:kMDItemTitle) printf '%s' "$base" ;;
esac
EOF

# Stand-in for stat that reports the dataless flag (a file iCloud has evicted
# from this Mac) for names containing "evicted"; everything else goes to the
# real stat.
cat > "$STUBS/stat" <<'EOF'
#!/bin/bash
last=""; for a in "$@"; do last="$a"; done
if [ "${1:-}" = "-f" ] && [ "${2:-}" = "%f" ]; then
  case "$(basename "$last")" in *evicted*) echo 1073741824; exit 0 ;; esac
fi
exec /usr/bin/stat "$@"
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
printf 'pdf book I' > "$CASE/src/indexed-book.pdf"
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
check "notification: added" grep -qF "Added 3 book(s) to Apple Books." "$CASE/notes"
check "notification: sent" grep -qF "Sent 1 e-book(s) to Apple Books." "$CASE/notes"
check "hint: page count and real title" grep -qE '^[0-9]+\. indexed-book\.pdf   \[pdf: 160 pages, title "A Real Title"\]$' "$CASE/prompt"
check "hint: no fake title from the file name" grep -qE '^[0-9]+\. a-book\.pdf$' "$CASE/prompt"
check "hint: none for a non-pdf" grep -qE '^[0-9]+\. novel-book\.epub$' "$CASE/prompt"

# --- extension case, and a name that's taken in Books/ -----------------------
new_case names
printf 'pdf book L' > "$CASE/src/LOUD-BOOK.PDF"
printf 'pdf book A' > "$CASE/src/a-book.pdf"
mkdir -p "$CASE/dest/Books"
printf 'an older edition' > "$CASE/dest/Books/a-book.pdf"
clean
check "no shell errors" no_shell_errors
check "upper-case .PDF handed over" grep -qxF "$CASE/dest/Books/LOUD-BOOK.PDF" "$CASE/calls"
check "report: upper-case .PDF added" grep -qF "added: LOUD-BOOK.PDF" "$CASE/out"
check "colliding book filed under a free name" [ -f "$CASE/dest/Books/a-book 2.pdf" ]
check "the book already in Books/ is untouched" grep -qxF "an older edition" "$CASE/dest/Books/a-book.pdf"
check "colliding book handed over under its new name" grep -qxF "$CASE/dest/Books/a-book 2.pdf" "$CASE/calls"
check "report: colliding book added" grep -qF "added: a-book 2.pdf" "$CASE/out"

# --- two identical book PDFs in one run --------------------------------------
new_case twins
printf 'pdf book T' > "$CASE/src/twin-book.pdf"
printf 'pdf book T' > "$CASE/src/twin-book copy.pdf"
clean FAKE_BOOKS_DELAY=1
check "no shell errors" no_shell_errors
check "first twin filed" [ -f "$CASE/dest/Books/twin-book.pdf" ]
check "second twin filed" [ -f "$CASE/dest/Books/twin-book copy.pdf" ]
check "handed over once" [ "$(wc -l < "$CASE/calls" | tr -d ' ')" = 1 ]
check "report: one added" [ "$(grep -c "added: twin-book" "$CASE/out")" = 1 ]
check "report: the other not added twice" grep -qF "same file as another book here, not added twice: twin-book" "$CASE/out"

# --- a folder Claude puts in Books -------------------------------------------
new_case folder
mkdir -p "$CASE/src/comic-books"
printf 'pdf book C' > "$CASE/src/comic-books/vol1.pdf"
clean
check "folder filed under Books/" [ -f "$CASE/dest/Books/comic-books/vol1.pdf" ]
check "folder not handed over" [ ! -s "$CASE/calls" ]
check "no Apple Books section" not grep -q "Apple Books" "$CASE/out"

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

# --- the copy in Books has been evicted from this Mac by iCloud --------------
# Its bytes aren't here, so it is matched by name and size instead of being
# downloaded for cmp. An evicted file with another name is not a match.
new_case evicted
printf 'pdf book E' > "$CASE/src/evicted-book.pdf"
printf 'not here!!' > "$CASE/lib/evicted-book.pdf"
printf 'pdf book P' > "$CASE/src/plain-book.pdf"
printf 'not here!!' > "$CASE/lib/evicted-other.pdf"
clean
check "no shell errors" no_shell_errors
check "evicted copy counts as already there" grep -qF "already in Books, not added again: evicted-book.pdf" "$CASE/out"
check "evicted copy: not handed over" not grep -q "evicted-book" "$CASE/calls"
check "evicted file with another name is no match" grep -qF "added: plain-book.pdf" "$CASE/out"

# --- an evicted copy, and the Desktop copy gets a free name when filed -------
# Filing "evicted-dune-book.pdf" again makes it "evicted-dune-book 2.pdf";
# the evicted copy in Books still carries the first name.
new_case evicted-renamed
printf 'pdf book D' > "$CASE/src/evicted-dune-book.pdf"
mkdir -p "$CASE/dest/Books"
printf 'filed the first time' > "$CASE/dest/Books/evicted-dune-book.pdf"
printf 'not here!!' > "$CASE/lib/evicted-dune-book.pdf"
clean
check "filed under a free name" [ -f "$CASE/dest/Books/evicted-dune-book 2.pdf" ]
check "matched by its Desktop name: not handed over" [ ! -s "$CASE/calls" ]
check "report: already there" grep -qF "already in Books, not added again: evicted-dune-book 2.pdf" "$CASE/out"

# --- an evicted copy in Books, and a second download of it on the Desktop ----
# "evicted-twin-book (1).pdf" is the same file under another name. It sorts
# first, and only its twin's name matches the evicted copy.
new_case evicted-twin
printf 'pdf book W' > "$CASE/src/evicted-twin-book.pdf"
printf 'pdf book W' > "$CASE/src/evicted-twin-book (1).pdf"
printf 'not here!!' > "$CASE/lib/evicted-twin-book.pdf"
clean
check "no shell errors" no_shell_errors
check "neither copy handed over" [ ! -s "$CASE/calls" ]
check "report: both already there" [ "$(grep -c "already in Books, not added again: evicted-twin-book" "$CASE/out")" = 2 ]

# --- before macOS 14 an evicted copy was a hidden ".NAME.icloud" stub --------
new_case icloud-stub
printf 'pdf book S' > "$CASE/src/stub-book.pdf"
printf 'stub' > "$CASE/lib/.stub-book.pdf.icloud"
clean
check "no shell errors" no_shell_errors
check "stub counts as already there: not handed over" [ ! -s "$CASE/calls" ]
check "report: already there" grep -qF "already in Books, not added again: stub-book.pdf" "$CASE/out"

# --- a wait setting with a leading zero is decimal, not bad octal ------------
new_case wait-08
printf 'pdf book A' > "$CASE/src/a-book.pdf"
start=$SECONDS
clean FAKE_BOOKS_MODE=ignore DESKTOP_CLEANER_BOOKS_WAIT=08
check "no shell errors" no_shell_errors
check "no arithmetic error" not grep -q "value too great for base" "$CASE/out"
check "runs to the end" grep -qF "not confirmed in Books: a-book.pdf" "$CASE/out"
took=$((SECONDS - start))
check "waits about 8 s" [ "$took" -ge 7 ]
check "…and not much longer" [ "$took" -lt 20 ]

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

# --- no Books library folder at all (Books never used) -----------------------
new_case nolibrary
printf 'pdf book A' > "$CASE/src/a-book.pdf"
clean DESKTOP_CLEANER_BOOKS_LIBS="$CASE/no-such-folder" DESKTOP_CLEANER_BOOKS_WAIT=2
check "no shell errors" no_shell_errors
check "handed over" grep -qF "$CASE/dest/Books/a-book.pdf" "$CASE/calls"
check "report: not confirmed" grep -qF "not confirmed in Books: a-book.pdf" "$CASE/out"
check "report doesn't blame access" not grep -q "Couldn't read Apple Books' library" "$CASE/out"

# --- iCloud holds Books' library: its container is left alone ----------------
# The container has an identical copy, but once the iCloud folder holds a book
# it is the library, so the container isn't searched and the book is added.
new_case icloud-active
mkdir -p "$CASE/icloud" "$CASE/container"
printf 'other book' > "$CASE/icloud/someone-else.pdf"
printf 'pdf book A' > "$CASE/src/a-book.pdf"
printf 'pdf book A' > "$CASE/container/stale-copy.pdf"
clean DESKTOP_CLEANER_BOOKS_LIBS="$CASE/icloud"$'\n'"$CASE/container" FAKE_BOOKS_LIB="$CASE/icloud"
check "no shell errors" no_shell_errors
check "container not searched: handed over" grep -qxF "$CASE/dest/Books/a-book.pdf" "$CASE/calls"
check "report: added" grep -qF "added: a-book.pdf" "$CASE/out"

# --- a stray non-book file doesn't make the iCloud folder the library --------
new_case icloud-stray
mkdir -p "$CASE/icloud" "$CASE/container"
printf 'note' > "$CASE/icloud/notes.txt"
printf 'pdf book A' > "$CASE/src/a-book.pdf"
printf 'pdf book A' > "$CASE/container/stored-copy.pdf"
clean DESKTOP_CLEANER_BOOKS_LIBS="$CASE/icloud"$'\n'"$CASE/container"
check "container searched: not handed over" [ ! -s "$CASE/calls" ]
check "report: already there" grep -qF "already in Books, not added again: a-book.pdf" "$CASE/out"

# --- an iCloud folder holding only evicted stubs (before macOS 14) or EPUB ---
# folders is still the library, so the container is left alone
for kind in stub epub; do
  new_case "icloud-$kind-only"
  mkdir -p "$CASE/icloud" "$CASE/container"
  if [ "$kind" = stub ]; then
    printf 'stub' > "$CASE/icloud/.someone-else.pdf.icloud"
  else
    mkdir -p "$CASE/icloud/Someone Else.epub/META-INF"
    printf 'x' > "$CASE/icloud/Someone Else.epub/META-INF/container.xml"
  fi
  printf 'pdf book A' > "$CASE/src/a-book.pdf"
  printf 'pdf book A' > "$CASE/container/stale-copy.pdf"
  clean DESKTOP_CLEANER_BOOKS_LIBS="$CASE/icloud"$'\n'"$CASE/container" FAKE_BOOKS_LIB="$CASE/icloud"
  check "container not searched: handed over" grep -qxF "$CASE/dest/Books/a-book.pdf" "$CASE/calls"
  check "report: added" grep -qF "added: a-book.pdf" "$CASE/out"
done

# --- an empty iCloud folder: Books' container is the library -----------------
new_case container-active
mkdir -p "$CASE/icloud" "$CASE/container"
printf 'pdf book A' > "$CASE/src/a-book.pdf"
printf 'pdf book A' > "$CASE/container/stored-copy.pdf"
clean DESKTOP_CLEANER_BOOKS_LIBS="$CASE/icloud"$'\n'"$CASE/container"
check "no shell errors" no_shell_errors
check "found in the container: not handed over" [ ! -s "$CASE/calls" ]
check "report: already there" grep -qF "already in Books, not added again: a-book.pdf" "$CASE/out"

# --- the container can't be read, and iCloud holds no books ------------------
new_case container-locked
mkdir -p "$CASE/icloud" "$CASE/container"
printf 'pdf book A' > "$CASE/src/a-book.pdf"
chmod 000 "$CASE/container"
clean DESKTOP_CLEANER_BOOKS_LIBS="$CASE/icloud"$'\n'"$CASE/container" FAKE_BOOKS_LIB="$CASE/container" DESKTOP_CLEANER_BOOKS_WAIT=2
chmod 755 "$CASE/container"
check "report: not confirmed" grep -qF "not confirmed in Books: a-book.pdf" "$CASE/out"
check "report: explains the access problem" grep -qF "Couldn't read Apple Books' library" "$CASE/out"
check "report: says how to allow it" grep -qF "Full Disk Access" "$CASE/out"

# --- Books' library is there but macOS won't let us read it ------------------
new_case locked
printf 'pdf book A' > "$CASE/src/a-book.pdf"
chmod 000 "$CASE/lib"
clean DESKTOP_CLEANER_BOOKS_WAIT=2
chmod 755 "$CASE/lib"
check "still filed" [ -f "$CASE/dest/Books/a-book.pdf" ]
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
