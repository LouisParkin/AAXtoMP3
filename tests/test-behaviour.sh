#!/usr/bin/env bash
# Behaviour tests for AAXtoMP3: chapter output, the coverage guard, and the
# control flow for truncated input, validation, no-clobber and cover art.
#
# The real script runs against stub ffmpeg, ffprobe, mp4art, mp4chaps and
# mediainfo in tests/stubs/. The stubs reproduce only what the script relies on
# (see tests/stubs/ffmpeg). They prove the script's logic and flags, not real
# audio decoding. Decoding is checked by hand on a real AAX file.
#
#   ./tests/test-behaviour.sh
set -u

cd "$(dirname "$0")/.." || exit 1
ROOT=$PWD
SCRIPT="$ROOT/AAXtoMP3"
export PATH="$ROOT/tests/stubs:$PATH"
AUTH=0123456789abcdef
pass=0; fail=0

ok()   { printf '  \033[32mPASS\033[0m %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail+1)); }
check(){ [ "$2" = "$3" ] && ok "$1" || { bad "$1"; printf '        expected: %s\n        actual:   %s\n' "$3" "$2"; }; }
has()  { if grep -qF -- "$3" <<<"$2"; then ok "$1"; else bad "$1"; printf '        missing: %s\n' "$3"; fi; }
lacks(){ if grep -qF -- "$3" <<<"$2"; then bad "$1"; printf '        unexpected: %s\n' "$3"; else ok "$1"; fi; }

work=$(mktemp -d)
# KEEP_WORK=1 leaves the per-test directories in place for inspection.
trap '[[ -n "${KEEP_WORK:-}" ]] || rm -rf "$work"' EXIT

# -------------------------------------------------------------- fixtures --
# Nested: Part One is a short announcement that sits before its two chapters.
NESTED='{"content_metadata":{"chapter_info":{"runtime_length_ms":705373,"chapters":[
 {"start_offset_ms":0,"length_ms":1000,"title":"Opening Credits"},
 {"start_offset_ms":1000,"length_ms":500,"title":"Part One","chapters":[
   {"start_offset_ms":1500,"length_ms":300000,"title":"Chapter 1"},
   {"start_offset_ms":301500,"length_ms":403873,"title":"Chapter 2"}]}]}}}'

WHOLE='{"content_metadata":{"chapter_info":{"runtime_length_ms":705373,"chapters":[
 {"start_offset_ms":0,"length_ms":705373,"title":"Whole Book"}]}}}'

# Make a book: an audible-cli style AAX, chapter JSON and cover.
# make_book <dir> <title> <json> <aax-content>
make_book() {
  local dir=$1 title=$2 json=$3 content=$4
  mkdir -p "$dir/src" "$dir/out"
  printf '%s\n' "$content" > "$dir/src/${title}-LC_128_44100_stereo.aax"
  printf '%s\n' "$json" > "$dir/src/${title}-chapters.json"
  printf 'jpg' > "$dir/src/${title}_(1215).jpg"
}

# Run the script for a book. Arguments are passed through; the book's title
# is given with -D so output lands in out/<title>/.
# run <dir> <title> [options...]
run() {
  local dir=$1 title=$2; shift 2
  export STUB_LOG="$dir/stub.log"
  (cd "$dir/src" && bash "$SCRIPT" -A "$AUTH" --use-audible-cli-data \
     -D '$title' -t "$dir/out" "$@" "${title}-LC_128_44100_stereo.aax") > "$dir/run.log" 2>&1
  RC=$?
  OUT=$(cat "$dir/run.log")
}

# Count files with a given extension under a directory.
count_ext() { find "$1" -type f -name "*.$2" 2>/dev/null | wc -l; }

# ------------------------------------------------- chapters and guard --
echo "chapter output from audible-cli data"

d=$work/nested
make_book "$d" Nested "$NESTED" "STUB AAX"
run "$d" Nested -e:m4b -c
check "chaptered run succeeds" "$RC" "0"
check "nested book yields 4 chapter files (announcement kept)" \
  "$(count_ext "$d/out/Nested" m4b)" "4"
m3u=$(find "$d/out/Nested" -name '*.m3u')
check "playlist has 4 entries" "$(grep -c '^#EXTINF' "$m3u")" "4"
has "playlist keeps the announcement title" "$(cat "$m3u")" "Part One"

d=$work/nested-single
make_book "$d" Nested "$NESTED" "STUB AAX"
run "$d" Nested -e:m4b
check "single-file run succeeds" "$RC" "0"
chapters=$(find "$d/out/Nested" -name '*.chapters.txt')
check "single-file chapter list has all 4 chapters" \
  "$(grep -c '^CHAPTER[0-9]*=' "$chapters")" "4"
has "single-file chapter list names Chapter 2" "$(cat "$chapters")" "CHAPTER3NAME=Chapter 2"

echo "coverage guard"

d=$work/guard-mismatch
make_book "$d" Guard "$(sed 's/705373/900000/' <<<"$NESTED")" "STUB AAX"
run "$d" Guard -e:m4b
has "guard warns when chapters fall short of the declared runtime" "$OUT" \
  "WARNING: chapter data covers 705.373s but runtime_length_ms declares 900s"

d=$work/guard-match
make_book "$d" Guard "$NESTED" "STUB AAX"
run "$d" Guard -e:m4b
lacks "guard stays quiet when chapters match the runtime" "$OUT" "WARNING"

# ------------------------------------------------ truncated and validation --
echo "truncated input"

d=$work/trunc-single
make_book "$d" Trunc "$WHOLE" "TRUNCATED"
run "$d" Trunc -e:m4b
check "truncated single-file book fails" "$([[ $RC -ne 0 ]] && echo fail || echo ok)" "fail"
has "truncated single-file book reports a decode error" "$OUT" "could not decode"
check "no output is left for a truncated single-file book" "$(count_ext "$d/out" m4b)" "0"

d=$work/trunc-chaptered
make_book "$d" Trunc "$NESTED" "TRUNCATED"
run "$d" Trunc -e:m4b -c
check "truncated chaptered book fails" "$([[ $RC -ne 0 ]] && echo fail || echo ok)" "fail"
check "no chapter files are left for a truncated book" "$(count_ext "$d/out" m4b)" "0"
check "truncated book is not marked complete" \
  "$(find "$d/out" -name .aaxconvert.done | wc -l)" "0"

echo "validation (-V)"

d=$work/validate-bad
make_book "$d" Trunc "$WHOLE" "TRUNCATED"
run "$d" Trunc -V
check "-V on a truncated file exits non-zero" "$([[ $RC -ne 0 ]] && echo fail || echo ok)" "fail"
has "-V reports the truncated file as invalid" "$OUT" "ERROR: Invalid File"

d=$work/validate-good
make_book "$d" Good "$WHOLE" "STUB AAX"
run "$d" Good -V
check "-V on a good file exits 0" "$RC" "0"
has "-V full decode passes a good file" "$OUT" "Test 3 SUCCESS"

# ---------------------------------------------------- no-clobber --
echo "no-clobber"

d=$work/nc-complete
make_book "$d" Done "$WHOLE" "STUB AAX"
run "$d" Done -e:m4b
check "first run completes" "$RC" "0"
check "completed book is marked" "$(find "$d/out" -name .aaxconvert.done | wc -l)" "1"
run "$d" Done -n -e:m4b
has "rerun with -n skips a completed book" "$OUT" "already complete. Skipping."

d=$work/nc-partial
make_book "$d" Part "$WHOLE" "STUB AAX"
mkdir -p "$d/out/Part"
printf 'partial' > "$d/out/Part/Part.m4b"
run "$d" Part -n -e:m4b
check "partial output without a marker is reprocessed" "$RC" "0"
lacks "partial output is not trusted as complete" "$OUT" "already complete"
check "partial output is replaced by the new conversion" \
  "$(cat "$d/out/Part/Part.m4b")" "stub"

d=$work/nc-missing
make_book "$d" Miss "$WHOLE" "STUB AAX"
run "$d" Miss -e:m4b
rm -f "$d/out/Miss/Miss.m4b"
run "$d" Miss -n -e:m4b
lacks "marker alone does not skip when the output is gone" "$OUT" "already complete"
check "missing output is recreated" "$(count_ext "$d/out/Miss" m4b)" "1"

# ----------------------------------------------------- command line --
echo "command line"

d=$work/cli-target
make_book "$d" Cli "$WHOLE" "STUB AAX"
(cd "$d/src" && bash "$SCRIPT" -A "$AUTH" -e:m4b -t "$d/missing" "Cli-LC_128_44100_stereo.aax") > "$d/run.log" 2>&1
check "missing target directory fails" "$([[ $? -ne 0 ]] && echo fail || echo ok)" "fail"
has "missing target directory is named" "$(cat "$d/run.log")" "does not exist"

d=$work/cli-typo
make_book "$d" Cli "$WHOLE" "STUB AAX"
run "$d" Cli --chaptred
check "unknown option fails instead of being treated as a file" \
  "$([[ $RC -ne 0 ]] && echo fail || echo ok)" "fail"

check "--version reports the fork version" \
  "$(bash "$SCRIPT" --version | head -1)" "AAXtoMP3 2.0.0"

# ------------------------------------------------------------ cover art --
echo "cover art"

d=$work/cover-parens
make_book "$d" 'Eric - (Discworld Novel 9)' "$WHOLE" "STUB AAX"
run "$d" 'Eric - (Discworld Novel 9)' -e:mp3
check "title with parentheses converts" "$RC" "0"
has "cover is found for a title with parentheses" "$OUT" "Adding cover art"
has "cover is embedded as attached picture" "$(cat "$d/stub.log")" "attached_pic"

d=$work/cover-plus
make_book "$d" 'Collection - Volume One: 20+ Stories' "$WHOLE" "STUB AAX"
run "$d" 'Collection - Volume One: 20+ Stories' -e:mp3
has "cover is found for a title with a plus sign" "$OUT" "Adding cover art"

d=$work/cover-ogg
make_book "$d" Ogg "$WHOLE" "STUB AAX"
run "$d" Ogg -o
check "Ogg output with a cover still converts" "$RC" "0"
lacks "Ogg output is not given an attached picture" "$(cat "$d/stub.log")" "attached_pic"

# --------------------------------------------------------------- resume --
echo "resume (--continue)"

FOUR='{"content_metadata":{"chapter_info":{"runtime_length_ms":4000,"chapters":[
 {"start_offset_ms":0,"length_ms":1000,"title":"A"},
 {"start_offset_ms":1000,"length_ms":1000,"title":"B"},
 {"start_offset_ms":2000,"length_ms":1000,"title":"C"},
 {"start_offset_ms":3000,"length_ms":1000,"title":"D"}]}}}'

d=$work/continue-empty
make_book "$d" Resume "$FOUR" "STUB AAX"
run "$d" Resume -e:m4b -c --continue 3
check "--continue without earlier chapters fails" "$([[ $RC -ne 0 ]] && echo fail || echo ok)" "fail"
has "--continue without a playlist says so" "$OUT" "needs the playlist"
check "--continue without earlier chapters writes no marker" \
  "$(find "$d/out" -name .aaxconvert.done | wc -l)" "0"

d=$work/continue-nofile
make_book "$d" Resume "$FOUR" "STUB AAX"
mkdir -p "$d/out/Resume"
printf '#EXTM3U\n' > "$d/out/Resume/Resume.m3u"
run "$d" Resume -e:m4b -c --continue 3
check "--continue with a playlist but no chapter files fails" "$([[ $RC -ne 0 ]] && echo fail || echo ok)" "fail"
has "--continue names the missing chapter file" "$OUT" "missing chapter 1"

d=$work/continue-resume
make_book "$d" Resume "$FOUR" "STUB AAX"
run "$d" Resume -e:m4b -c
book=$(find "$d/out" -name '*.m3u' -printf '%h\n' -quit)
rm -f "$book/.aaxconvert.done" "$book/Resume-3 C.m4b" "$book/Resume-4 D.m4b"
head -n 5 "$book/Resume.m3u" >| "$book/Resume.m3u.tmp"
mv "$book/Resume.m3u.tmp" "$book/Resume.m3u"
run "$d" Resume -e:m4b -c --continue 3
check "--continue resumes a partial book" "$RC" "0"
check "--continue restores the later chapters" "$(count_ext "$book" m4b)" "4"
check "--continue playlist lists every chapter once" "$(grep -c '^#EXTINF' "$book/Resume.m3u")" "4"
check "--continue marks the finished book" "$(find "$book" -name .aaxconvert.done | wc -l)" "1"

# ------------------------------------------------------------- cover size --
echo "cover size"

d=$work/cover-size
make_book "$d" Sized "$WHOLE" "STUB AAX"
printf 'small' > "$d/src/Sized_(500).jpg"
printf 'LARGE' > "$d/src/Sized_(1215).jpg"
run "$d" Sized -e:mp3
copied=$(find "$d/out" -name '*.jpg' -print -quit)
check "the larger cover is the one copied" "$(cat "$copied")" "LARGE"

# ------------------------------------------------------------- summary --
echo
printf 'passed %d, failed %d\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
