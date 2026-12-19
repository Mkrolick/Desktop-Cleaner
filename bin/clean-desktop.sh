#!/bin/bash
#
# Desktop Cleaner — orchestrator
#
# Moves loose items off the Desktop into ~/Documents/Filed, sorted by file
# type. Runs headless — the "Clean Desktop.app" launcher invokes it in the
# background with output captured to a log; the result is reported via a macOS
# notification. Claude Code (headless, with NO file tools) only *classifies*
# each item into a bucket name; THIS SCRIPT performs every filesystem
# operation. That split is what makes the safety guarantees real rather than
# model-dependent:
#
#   • Never deletes  — this script never calls `rm`.
#   • Never overwrites — it computes a guaranteed-free target name and uses
#                        `mv -n`; a collision becomes "name 2.ext", "name 3.ext".
#   • Can't fake success — success is read from the filesystem (did the file
#                        actually move?), not from Claude's exit code, so an
#                        auth/network error aborts cleanly with nothing moved.
#
# Books also go to Apple Books: a book filed under Books/ that Apple Books can
# open (pdf, epub, ibooks) is handed to it with `open`. Books keeps its own copy,
# so the filed one stays put. The same rule holds there: a PDF only counts as
# added once an identical copy is in Books' library folder, and a PDF that is
# already there is not handed over again.
#
# Config (overridable, used for testing):
#   DESKTOP_CLEANER_SRC           source folder      (default: ~/Desktop)
#   DESKTOP_CLEANER_DEST          destination folder (default: ~/Documents/Filed)
#   DESKTOP_CLEANER_LAUNCHER      launcher filename to never move
#   DESKTOP_CLEANER_BOOKS_IMPORT  0 = file books but don't add them to Apple Books
#   DESKTOP_CLEANER_BOOKS_OPEN    program that hands one file to Apple Books
#                                 (default: open -g -a Books)
#   DESKTOP_CLEANER_BOOKS_LIBS    Apple Books library folders, one per line
#   DESKTOP_CLEANER_BOOKS_WAIT    seconds to wait for Books to take the PDFs
#                                 (default: 90)

set -u

# --- locate self BEFORE any cd ----------------------------------------------
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SELF_DIR/.." && pwd)"
PROMPT_FILE="$REPO_DIR/prompt/sort-prompt.md"

# --- locate claude (a Finder-launched app has a bare PATH, no rc) ------------
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$HOME/.npm-global/bin:$PATH"
CLAUDE_BIN="$(command -v claude 2>/dev/null || true)"
if [ -z "$CLAUDE_BIN" ]; then
  for c in \
    "$HOME/.local/bin/claude" \
    /opt/homebrew/bin/claude \
    /usr/local/bin/claude \
    "$HOME/.npm-global/bin/claude" \
    "$HOME"/.nvm/versions/node/*/bin/claude \
    "$HOME/.volta/bin/claude" \
    "$HOME"/.fnm/node-versions/*/installation/bin/claude \
    "$HOME/.bun/bin/claude"; do
    if [ -x "$c" ]; then CLAUDE_BIN="$c"; break; fi
  done
fi
# Test hook: let a harness substitute the classifier binary.
CLAUDE_BIN="${DESKTOP_CLEANER_CLAUDE:-$CLAUDE_BIN}"
# claude may be an npm script whose `#!/usr/bin/env node` needs its own bin dir
# (nvm/fnm/bun layouts) — put it on PATH so the shebang resolves from Finder.
[ -n "$CLAUDE_BIN" ] && PATH="$(dirname "$CLAUDE_BIN"):$PATH"

# --- config -----------------------------------------------------------------
SRC="${DESKTOP_CLEANER_SRC:-$HOME/Desktop}"
DEST="${DESKTOP_CLEANER_DEST:-$HOME/Documents/Filed}"
LAUNCHER_NAME="${DESKTOP_CLEANER_LAUNCHER:-Clean Desktop.app}"
LOG="$DEST/.cleanup-log.txt"
# For notifications: "Documents/Filed" rather than the full path, when under $HOME.
DEST_SHOW="${DEST#"$HOME"/}"

# The only bucket names Claude may choose; anything else is treated as Misc.
VALID_BUCKETS="Screenshots Images Books PDFs Documents Spreadsheets Presentations Archives Installers Audio Video Code Folders Misc"

# Apple Books keeps its library in one folder: in iCloud Drive when Books syncs
# through it (the default), or in its container on this Mac when it doesn't.
# One folder per line, in that order. The first folder that holds any book is
# taken to be the library and the ones after it are not searched, so on a Mac
# that syncs, Books' container (which macOS guards separately) is never read.
BOOKS_IMPORT="${DESKTOP_CLEANER_BOOKS_IMPORT:-1}"
BOOKS_OPEN="${DESKTOP_CLEANER_BOOKS_OPEN:-}"
BOOKS_WAIT="${DESKTOP_CLEANER_BOOKS_WAIT:-90}"
# 10#: a leading zero would otherwise make bash read "08" as bad octal.
case "$BOOKS_WAIT" in ''|*[!0-9]*) BOOKS_WAIT=90 ;; *) BOOKS_WAIT=$((10#$BOOKS_WAIT)) ;; esac
BOOKS_LIBS="${DESKTOP_CLEANER_BOOKS_LIBS:-$HOME/Library/Mobile Documents/iCloud~com~apple~iBooks/Documents
$HOME/Library/Containers/com.apple.BKAgentService/Data/Documents/iBooks/Books}"

notify() { # best-effort macOS notification (survives an auto-closed window)
  if command -v osascript >/dev/null 2>&1; then
    # The message goes in as an argument, not spliced into the script, so a
    # quote or backslash in it (say, from a custom DEST) can't break the AppleScript.
    osascript -e 'on run argv' \
      -e 'display notification (item 1 of argv) with title "Desktop Cleaner"' \
      -e 'end run' "$1" >/dev/null 2>&1 || true
  fi
}

pdf_hint() { # "   [pdf: 160 pages, title "…"]" from Spotlight; nothing if it has no data
  command -v mdls >/dev/null 2>&1 || return 0
  local base pages title info=""
  base="$(basename "$1")"
  pages="$(mdls -raw -nullMarker '' -name kMDItemNumberOfPages "$1" 2>/dev/null | tr -cd '0-9')"
  title="$(mdls -raw -nullMarker '' -name kMDItemTitle "$1" 2>/dev/null)"
  # For a file Spotlight hasn't indexed yet, the "title" is just the file name.
  case "$title" in "$base"|"${base%.*}") title="" ;; esac
  title="$(printf '%s' "$title" | tr '\n\t\r' '   ' | cut -c1-100)"
  [ -n "$pages" ] && info="$pages pages"
  [ -n "$title" ] && info="${info:+$info, }title \"$title\""
  [ -n "$info" ] && printf '   [pdf: %s]' "$info"
  return 0
}

books_libs_active() { # the library folders to search, one per line: each one in
  #                     BOOKS_LIBS that exists, up to the first that holds a book
  local lib
  while IFS= read -r lib; do
    { [ -n "$lib" ] && [ -d "$lib" ]; } || continue
    printf '%s\n' "$lib"
    # A book is a .pdf, .epub or .ibooks (Books keeps an EPUB as a folder), or
    # the hidden ".NAME.icloud" stub of one that iCloud evicted before macOS 14.
    # Anything else, like a stray note or Books.plist, doesn't count.
    [ -n "$(find "$lib" \( -iname '*.pdf' -o -iname '*.epub' -o -iname '*.ibooks' \
      -o -iname '.*.pdf.icloud' -o -iname '.*.epub.icloud' -o -iname '.*.ibooks.icloud' \) \
      -print -quit 2>/dev/null)" ] && return 0
  done <<< "$BOOKS_LIBS"
  return 0
}

is_pdf_file() { # a regular file, not a link, ending in .pdf in any case
  { [ -f "$1" ] && [ ! -L "$1" ]; } || return 1
  case "$(printf '%s' "${1##*.}" | tr 'A-Z' 'a-z')" in pdf) return 0 ;; esac
  return 1
}

books_lib_has() { # books_lib_has FILE [NAME]: 0 if a byte-identical copy of FILE
  #                 is in an Apple Books library. NAME is what FILE was called on
  #                 the Desktop, if filing it gave it a free name like "X 2.pdf".
  local size lib cand flags cname
  size="$(stat -f %z "$1" 2>/dev/null)" || return 1
  while IFS= read -r lib; do
    # Before macOS 14, a book iCloud evicted from this Mac was a hidden
    # ".NAME.icloud" stub in its place.
    [ -e "$lib/.$(basename "$1").icloud" ] && return 0
    [ -n "${2:-}" ] && [ -e "$lib/.$2.icloud" ] && return 0
    while IFS= read -r -d '' cand; do
      # A book iCloud has evicted from this Mac (SF_DATALESS) would be
      # downloaded just to compare it; a same-size one under either of the
      # file's names is a match.
      flags="$(stat -f %f "$cand" 2>/dev/null)"
      if [ -n "$flags" ] && [ $(( flags & 0x40000000 )) -ne 0 ]; then
        cname="$(basename "$cand")"
        { [ "$cname" = "$(basename "$1")" ] || [ "$cname" = "${2:-}" ]; } && return 0
        continue
      fi
      cmp -s "$1" "$cand" && return 0
    done < <(find "$lib" -type f -size "${size}c" -print0 2>/dev/null)
  done < <(books_libs_active)
  return 1
}

twin_in_lib() { # twin_in_lib I: 0 if another PDF filed this run that is already
  #               in Books is byte-identical to books_filed[I]
  local k=0
  while [ "$k" -lt "${#books_filed[@]}" ]; do
    if [ "$k" -ne "$1" ] && [ "${inlib[$k]}" = 1 ] &&
       cmp -s "${books_filed[$1]}" "${books_filed[$k]}"; then
      return 0
    fi
    k=$((k + 1))
  done
  return 1
}

same_as_handed() { # 0 if $1 is byte-identical to a PDF already handed over this run
  local p
  for p in ${books_pending[@]+"${books_pending[@]}"}; do
    cmp -s "$1" "$p" && return 0
  done
  return 1
}

books_lib_readable() { # 0 unless a library folder that has to be searched can't be listed
  local lib
  while IFS= read -r lib; do
    ls "$lib" >/dev/null 2>&1 || return 1
  done < <(books_libs_active)
  return 0
}

hand_to_books() { # give one file to Apple Books; it imports a copy
  if [ -n "$BOOKS_OPEN" ]; then
    "$BOOKS_OPEN" "$1" >/dev/null 2>&1
  else
    open -g -a Books "$1" >/dev/null 2>&1
  fi
}

echo "🧹 Desktop Cleaner"
echo "   from: $SRC"
echo "   to:   $DEST"
echo

# --- preflight --------------------------------------------------------------
if [ ! -d "$SRC" ]; then
  echo "❌ Source folder not found: $SRC"
  notify "Source folder not found — nothing moved."
  exit 1
fi
# Access probe — tell a genuine TCC denial apart from an empty Desktop.
if ! ls "$SRC" >/dev/null 2>&1; then
  echo "❌ macOS is blocking access to: $SRC"
  echo "   Grant access in System Settings ▸ Privacy & Security ▸ Files & Folders"
  echo "   (or Full Disk Access) for \"Clean Desktop\" (or your terminal, if"
  echo "   running by hand), then try again."
  notify "Blocked by macOS — grant Files & Folders access and retry."
  exit 1
fi
# Destination must not live inside the source, or we'd try to sort our own output.
case "$DEST/" in
  "$SRC/"*)
    echo "❌ Destination ($DEST) must not be inside the source ($SRC)."
    notify "Destination is inside the source — nothing moved."
    exit 1 ;;
esac
if [ ! -f "$PROMPT_FILE" ]; then
  echo "❌ Missing prompt file: $PROMPT_FILE"
  notify "Repo files missing — was the repo moved? Re-run install.sh. Nothing moved."
  exit 1
fi
if [ -z "$CLAUDE_BIN" ]; then
  echo "❌ Could not find the 'claude' command."
  echo "   Run 'which claude' in Terminal; if it prints a path, symlink it into"
  echo "   ~/.local/bin and try again."
  notify "Could not find the 'claude' command — nothing moved."
  exit 1
fi
if ! mkdir -p "$DEST" 2>/dev/null; then
  echo "❌ Could not create destination: $DEST"
  notify "Could not create $DEST_SHOW — grant Files & Folders access. Nothing moved."
  exit 1
fi

# --- enumerate movable items (array survives spaces/quotes/newlines) --------
names=()
for path in "$SRC"/*; do
  # Include real entries AND broken aliases/symlinks (-L); a plain glob already
  # skips dotfiles, so hidden files are left alone.
  if [ -e "$path" ] || [ -L "$path" ]; then :; else continue; fi
  base="$(basename "$path")"
  [ "$base" = "$LAUNCHER_NAME" ] && continue
  # Also spare the retired pre-app launcher so a repo pull without a reinstall
  # doesn't sort the user's own launcher into a bucket mid-run.
  [ "$base" = "Clean Desktop.command" ] && continue
  names+=("$base")
done

n=${#names[@]}
if [ "$n" -eq 0 ]; then
  echo "✨ Desktop is already clean — nothing to move."
  notify "Desktop is already clean — nothing to move."
  exit 0
fi

echo "Found $n item(s). Asking Claude to classify them…"
echo

# --- build a numbered manifest (indices, not names, are the source of truth) -
manifest=""
i=0
while [ "$i" -lt "$n" ]; do
  idx=$((i + 1))
  raw="${names[$i]}"
  disp="$(printf '%s' "$raw" | tr '\n\t' '  ')"   # one line per item for display
  hint=""
  case "$raw" in
    *.[Pp][Dd][Ff])
      # Page count and title tell a book from a two-page handout.
      if [ -f "$SRC/$raw" ] && [ ! -L "$SRC/$raw" ]; then
        hint="$(pdf_hint "$SRC/$raw")"
      fi ;;
    *.*) : ;;  # has an extension; let Claude classify by it
    *)
      if [ -f "$SRC/$raw" ]; then
        hint="   [type: $(file -b "$SRC/$raw" 2>/dev/null | tr '\n\t' '  ')]"
      fi ;;
  esac
  if [ -d "$SRC/$raw" ] && [ ! -L "$SRC/$raw" ]; then
    case "$raw" in
      *.app) : ;;                      # app bundle -> Installers (by extension)
      *) hint="   [type: folder]" ;;
    esac
  fi
  manifest="$manifest$idx. $disp$hint
"
  i=$((i + 1))
done

# --- ask Claude to classify (NO tools: pure text in, text out) --------------
cd "$HOME" 2>/dev/null || true
FULL_PROMPT="$(cat "$PROMPT_FILE")

## Items to classify
Output one line per item: the number, a space, then exactly one bucket from:
$VALID_BUCKETS
Output ONLY those lines.

$manifest"

CLASS_OUT="$(printf '%s' "$FULL_PROMPT" | "$CLAUDE_BIN" -p 2>&1)"

# --- parse "<index> <bucket>" lines into a bucket per item ------------------
# Here-string (not a pipe) so the loop runs in this shell and the array sticks.
buckets=()
i=0
while [ "$i" -lt "$n" ]; do buckets+=(""); i=$((i + 1)); done

valid_count=0
while read -r num bkt _; do
  num="$(printf '%s' "$num" | tr -cd '0-9')"        # tolerate "1." / "1)"
  bkt="$(printf '%s' "$bkt" | tr -cd 'A-Za-z')"     # tolerate "Images." etc.
  [ -n "$num" ] || continue
  { [ "$num" -ge 1 ] && [ "$num" -le "$n" ]; } || continue
  ok=0
  for b in $VALID_BUCKETS; do [ "$b" = "$bkt" ] && ok=1 && break; done
  [ "$ok" -eq 1 ] || continue
  if [ -z "${buckets[$((num - 1))]}" ]; then
    buckets[$((num - 1))]="$bkt"
    valid_count=$((valid_count + 1))
  fi
done <<< "$CLASS_OUT"

if [ "$valid_count" -eq 0 ]; then
  echo "❌ Claude returned no usable classifications — nothing was moved."
  echo "   (Usually this means Claude isn't logged in or hit an error.)"
  echo "   Its output was:"
  echo "   ----"
  printf '%s\n' "$CLASS_OUT" | head -15 | sed 's/^/   /'
  echo "   ----"
  notify "Cleanup did NOT run — Claude error. Nothing moved."
  exit 1
fi

# Anything Claude didn't classify is filed under Misc so nothing is left behind.
default_misc=0
i=0
while [ "$i" -lt "$n" ]; do
  if [ -z "${buckets[$i]}" ]; then
    buckets[$i]="Misc"
    default_misc=$((default_misc + 1))
  fi
  i=$((i + 1))
done

# --- move everything ourselves: free name + `mv -n`, verified per item ------
moved=0
failed=0
moved_buckets=""
books_filed=()   # where each item filed under Books/ ended up…
books_from=()    # …and what it was called on the Desktop
i=0
while [ "$i" -lt "$n" ]; do
  base="${names[$i]}"
  bkt="${buckets[$i]}"
  src_path="$SRC/$base"
  tdir="$DEST/$bkt"
  mkdir -p "$tdir" 2>/dev/null

  # Compute a target name that does not already exist (no overwrite, no nesting).
  target="$tdir/$base"
  if [ -e "$target" ] || [ -L "$target" ]; then
    ext="${base##*.}"
    if [ "$ext" = "$base" ]; then stem="$base"; dot=""; else stem="${base%.*}"; dot=".$ext"; fi
    k=2
    while [ -e "$tdir/$stem $k$dot" ] || [ -L "$tdir/$stem $k$dot" ]; do k=$((k + 1)); done
    target="$tdir/$stem $k$dot"
  fi

  mv -n "$src_path" "$target" 2>/dev/null
  # Trust the filesystem, not mv's status: the source must be gone and the
  # target must now exist for this to count as moved.
  if { [ ! -e "$src_path" ] && [ ! -L "$src_path" ]; } && { [ -e "$target" ] || [ -L "$target" ]; }; then
    moved=$((moved + 1))
    moved_buckets="$moved_buckets $bkt"
    if [ "$bkt" = "Books" ]; then
      books_filed+=("$target")
      books_from+=("$base")
    fi
  else
    failed=$((failed + 1))
  fi
  i=$((i + 1))
done

# --- hand filed books to Apple Books ------------------------------------------
# Books imports a copy of each file, so nothing here can lose a book: the filed
# copy stays in Books/ whatever happens. As with the moves, success is read from
# the filesystem. A PDF counts as added once an identical copy is in Books'
# library folder. EPUBs are unpacked on import, so they can't be matched to a
# copy and are reported as sent. Formats Books can't open (mobi, azw3, djvu, …)
# are only filed.
books_added=()     # PDFs now in Apple Books
books_had=()       # PDFs that were already there, so not handed over again
books_twin=()      # PDFs identical to another one handed over in this run
books_sent=()      # EPUB/iBooks files handed over (can't be checked)
books_missing=()   # handed over (or `open` failed) but never showed up
books_pending=()
if [ "$BOOKS_IMPORT" = "1" ] && [ "${#books_filed[@]}" -gt 0 ]; then
  # First find the PDFs that are in Books already. A PDF also counts when a
  # byte-identical one filed in this run does: a copy iCloud has evicted only
  # matches by name, and a second download ("X (1).pdf") has another name.
  inlib=()
  j=0
  while [ "$j" -lt "${#books_filed[@]}" ]; do
    inlib[$j]=0
    if is_pdf_file "${books_filed[$j]}" &&
       books_lib_has "${books_filed[$j]}" "${books_from[$j]}"; then
      inlib[$j]=1
    fi
    j=$((j + 1))
  done
  j=0
  while [ "$j" -lt "${#books_filed[@]}" ]; do
    b="${books_filed[$j]}"
    cur=$j
    j=$((j + 1))
    [ -f "$b" ] && [ ! -L "$b" ] || continue
    name="$(basename "$b")"
    case "$(printf '%s' "${name##*.}" | tr 'A-Z' 'a-z')" in
      pdf)
        if [ "${inlib[$cur]}" = 1 ] || twin_in_lib "$cur"; then
          books_had+=("$name")
        elif same_as_handed "$b"; then
          books_twin+=("$name")
        elif hand_to_books "$b"; then
          books_pending+=("$b")
        else
          books_missing+=("$name")
        fi ;;
      epub|ibooks)
        if hand_to_books "$b"; then books_sent+=("$name"); else books_missing+=("$name"); fi ;;
      *) : ;;
    esac
  done
  # Books has to launch and copy each file in; wait for every PDF to land.
  deadline=$((SECONDS + BOOKS_WAIT))
  while [ "${#books_pending[@]}" -gt 0 ]; do
    still=()
    for b in "${books_pending[@]}"; do
      if books_lib_has "$b"; then books_added+=("$(basename "$b")"); else still+=("$b"); fi
    done
    books_pending=(${still[@]+"${still[@]}"})
    { [ "${#books_pending[@]}" -eq 0 ] || [ "$SECONDS" -ge "$deadline" ]; } && break
    sleep 2
  done
  for b in ${books_pending[@]+"${books_pending[@]}"}; do books_missing+=("$(basename "$b")"); done
fi
# Missing because Books' library couldn't even be read (macOS asks once whether
# Clean Desktop may access iCloud Drive or other apps' data, and remembers a
# no), rather than because Books didn't take them?
books_blind=0
if [ "${#books_missing[@]}" -gt 0 ] && ! books_lib_readable; then books_blind=1; fi

# --- report (numbers come from the filesystem, not from Claude) -------------
echo "✅ Moved $moved of $n item(s) into $DEST"
[ "$default_misc" -gt 0 ] && echo "   ($default_misc not auto-classified → Misc/)"
for b in $VALID_BUCKETS; do
  c=0
  for x in $moved_buckets; do [ "$x" = "$b" ] && c=$((c + 1)); done
  [ "$c" -gt 0 ] && printf '   • %-13s %d\n' "$b" "$c"
done
if [ "$failed" -gt 0 ]; then
  echo
  echo "⚠️  $failed item(s) could NOT be moved and remain on your Desktop."
  echo "   Nothing was deleted or overwritten."
fi
if [ $(( ${#books_added[@]} + ${#books_had[@]} + ${#books_twin[@]} + ${#books_sent[@]} + ${#books_missing[@]} )) -gt 0 ]; then
  echo
  echo "📚 Apple Books"
  for x in ${books_added[@]+"${books_added[@]}"}; do echo "   • added: $x"; done
  for x in ${books_had[@]+"${books_had[@]}"}; do echo "   • already in Books, not added again: $x"; done
  for x in ${books_twin[@]+"${books_twin[@]}"}; do echo "   • same file as another book here, not added twice: $x"; done
  for x in ${books_sent[@]+"${books_sent[@]}"}; do echo "   • sent (an EPUB can't be checked): $x"; done
  for x in ${books_missing[@]+"${books_missing[@]}"}; do echo "   ⚠️  not confirmed in Books: $x (still in $DEST/Books)"; done
  if [ "$books_blind" = "1" ]; then
    echo "   Couldn't read Apple Books' library to check. To allow it, turn on"
    echo "   \"Clean Desktop\" in System Settings ▸ Privacy & Security ▸ Full Disk Access."
  fi
fi

# --- audit log --------------------------------------------------------------
{
  echo "===== $(date '+%Y-%m-%d %H:%M:%S') ====="
  echo "Moved $moved of $n item(s) into $DEST"
  [ "$failed" -gt 0 ] && echo "  $failed could not be moved (left on Desktop)"
  for x in ${books_added[@]+"${books_added[@]}"}; do echo "  Added to Apple Books: $x"; done
  for x in ${books_had[@]+"${books_had[@]}"}; do echo "  Already in Apple Books: $x"; done
  for x in ${books_twin[@]+"${books_twin[@]}"}; do echo "  Not added twice (same file as another book in this run): $x"; done
  for x in ${books_sent[@]+"${books_sent[@]}"}; do echo "  Sent to Apple Books (EPUB, unchecked): $x"; done
  for x in ${books_missing[@]+"${books_missing[@]}"}; do echo "  Not confirmed in Apple Books (filed in Books/): $x"; done
  echo
} >> "$LOG" 2>/dev/null || true

books_note=""
[ "${#books_added[@]}" -gt 0 ] && books_note="$books_note Added ${#books_added[@]} book(s) to Apple Books."
[ "${#books_sent[@]}" -gt 0 ] && books_note="$books_note Sent ${#books_sent[@]} e-book(s) to Apple Books."
[ "${#books_missing[@]}" -gt 0 ] && books_note="$books_note ${#books_missing[@]} book(s) not confirmed in Apple Books — see .last-run.txt."

if [ "$failed" -gt 0 ] || [ "$moved" -eq 0 ]; then
  notify "Moved $moved item(s); $failed could not move.$books_note"
  exit 1
fi
notify "Cleaned up $moved item(s) into $DEST_SHOW.$books_note"
exit 0
