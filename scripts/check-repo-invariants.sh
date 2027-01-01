#!/usr/bin/env bash
set -euo pipefail

export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
ERROR_COUNT=0

usage() {
  cat <<'EOF'
Usage: scripts/check-repo-invariants.sh [--repo-root <dir>] [--help]

Hermetically enforces recurring quality-compounding repository invariants without
invoking blood, cargo, or rustc:
  1. WorkflowCommand & WorkflowActivationCompletion rebuilders explicitly bind
     and forward every declared field across shorthand and qualified enum paths,
     or-patterns, guarded match arms, and comma-less Blood 0.0.25 match arms
     (preventing silent Blood 0.0.25 defaulted enum-field drops and `..` pattern
     wildcards).
  2. Zero unyielded busy-spin polling loops (`while`, `loop`, or `for` polling
     MemoryCoreControl completions/RPCs or incrementing tight `spin` counters
     without a true blocking/yielding `sleep`/`yield`/`recv` call) that starve
     PoolTasks pollers under `--release --guard`.
  3. Zero unchecked `(std.sys.)Net.accept_nonblocking(` call sites in files that
     neither handle `.WouldBlock` nor restore blocking mode via
     `set_nonblocking(..., false)`.

Options:
  --repo-root <dir>  Check a specific repository directory (default: repo root).
  --help, -h         Print this help text.
EOF
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

usage_die() {
  printf 'error: %s\n' "$*" >&2
  usage >&2
  exit 2
}

record_error() {
  printf 'error: %s\n' "$*" >&2
  ERROR_COUNT=$((ERROR_COUNT + 1))
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --repo-root)
      [ "$#" -ge 2 ] || usage_die "--repo-root requires a directory path"
      REPO_ROOT="$2"
      shift 2
      ;;
    --repo-root=*)
      REPO_ROOT="${1#--repo-root=}"
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      usage_die "unknown argument: $1"
      ;;
  esac
done

[ -d "${REPO_ROOT}" ] || die "repository root does not exist: ${REPO_ROOT}"
REPO_ROOT="$(cd "${REPO_ROOT}" && pwd)"

# ----------------------------------------------------------------------------
# Layer 0: Shared Blood 0.0.25 lexical sanitizer & header expression grammar
# ----------------------------------------------------------------------------
# Masks string literals (`"..."` and `"""..."""` with `${...}` interpolation
# and `$$`/`\"`/`\\` escapes, `b"..."`, `r#*"..."#*`, and `br#*"..."#*`),
# character literals (`'...'`), and `//` line comments while preserving
# 1-based `\n` line boundaries and exact byte offsets within each line.
# String/char delimiters and `${...}` interpolations emit width-preserving
# balanced `(` ... `)` groups so every literal and `${Struct { ... }}` behaves
# as a parenthesized operand expression in the Blood 0.0.25 header parser.

read -r -d '' AWK_SHARED_LIB <<'AWK_EOF' || true
function lex_reset() {
  lex_state = 0; interp_depth = 0; raw_close = ""
  delete interp_kind; delete interp_braces
}

function spaces_of_len(n,    s) {
  s = ""
  while (length(s) < n) s = s " "
  return s
}

function sanitize_line(line,    n, i, j, ch, next_ch, rc_len, open_len, out, saved_kind) {
  sub(/\r$/, "", line)
  if (lex_state == 0 && interp_depth == 0 && line !~ /[\/"']/) return line
  if (lex_state == 2 && index(line, "\"\"\"") == 0 && index(line, "\\") == 0 && index(line, "$") == 0) {
    gsub(/./, " ", line); return line
  }
  if (lex_state == 3 && index(line, raw_close) == 0) {
    gsub(/./, " ", line); return line
  }

  n = length(line); i = 1; out = ""
  while (i <= n) {
    ch = substr(line, i, 1)
    next_ch = (i < n ? substr(line, i + 1, 1) : "")
    if (lex_state == 0) {
      if (ch == "/" && next_ch == "/") break
      if (ch == "{" && interp_depth > 0) { interp_braces[interp_depth]++; out = out "{"; i++; continue }
      if (ch == "}" && interp_depth > 0) {
        interp_braces[interp_depth]--
        if (interp_braces[interp_depth] == 0) {
          saved_kind = interp_kind[interp_depth]; interp_depth--; lex_state = saved_kind
          out = out ")"; i++; continue
        }
        out = out "}"; i++; continue
      }
      if (ch == "b" && next_ch == "r" && (i == 1 || substr(line, i - 1, 1) !~ /[A-Za-z0-9_#]/)) {
        j = i + 2
        while (j <= n && substr(line, j, 1) == "#") j++
        if (j <= n && substr(line, j, 1) == "\"") {
          raw_close = "\"" substr(line, i + 2, j - i - 2); open_len = j - i + 1
          lex_state = 3; out = out spaces_of_len(open_len - 1) "("; i = j + 1; continue
        }
      }
      if (ch == "r" && (i == 1 || substr(line, i - 1, 1) !~ /[A-Za-z0-9_#]/)) {
        j = i + 1
        while (j <= n && substr(line, j, 1) == "#") j++
        if (j <= n && substr(line, j, 1) == "\"") {
          raw_close = "\"" substr(line, i + 1, j - i - 1); open_len = j - i + 1
          lex_state = 3; out = out spaces_of_len(open_len - 1) "("; i = j + 1; continue
        }
      }
      if (ch == "b" && next_ch == "\"" && (i == 1 || substr(line, i - 1, 1) !~ /[A-Za-z0-9_#]/)) {
        lex_state = 5; out = out " ("; i += 2; continue
      }
      if (ch == "\"" && substr(line, i, 3) == "\"\"\"") { lex_state = 2; out = out "  ("; i += 3; continue }
      if (ch == "\"") { lex_state = 1; out = out "("; i++; continue }
      if (ch == "'") { lex_state = 4; out = out "("; i++; continue }
      out = out ch; i++
    } else if (lex_state == 1 || lex_state == 2) {
      if (ch == "\\") { out = out (i < n ? "  " : " "); i += 2; continue }
      if (ch == "$" && next_ch == "$") { out = out "  "; i += 2; continue }
      if (ch == "$" && next_ch == "{") {
        interp_depth++; interp_kind[interp_depth] = lex_state; interp_braces[interp_depth] = 1
        lex_state = 0; out = out " ("; i += 2; continue
      }
      if (lex_state == 1 && ch == "\"") { lex_state = 0; out = out ")"; i++; continue }
      if (lex_state == 2 && ch == "\"" && substr(line, i, 3) == "\"\"\"") { lex_state = 0; out = out ")  "; i += 3; continue }
      out = out " "; i++
    } else if (lex_state == 3) {
      rc_len = length(raw_close)
      if (substr(line, i, rc_len) == raw_close) {
        lex_state = 0; out = out ")" spaces_of_len(rc_len - 1); i += rc_len; continue
      }
      out = out " "; i++
    } else if (lex_state == 4) {
      if (ch == "\\") { out = out (i < n ? "  " : " "); i += 2; continue }
      if (ch == "'") { lex_state = 0; out = out ")"; i++; continue }
      out = out " "; i++
    } else if (lex_state == 5) {
      if (ch == "\\") { out = out (i < n ? "  " : " "); i += 2; continue }
      if (ch == "\"") { lex_state = 0; out = out ")"; i++; continue }
      out = out " "; i++
    }
  }
  return out
}

function trim(s) {
  sub(/^[ \t\r\n]+/, "", s); sub(/[ \t\r\n]+$/, "", s)
  return s
}

function find_matching_delim(text, open_pos, open_ch, close_ch,    n, i, d, ch) {
  if (open_pos <= 0 || substr(text, open_pos, 1) != open_ch) return 0
  n = length(text); d = 1
  for (i = open_pos + 1; i <= n; i++) {
    ch = substr(text, i, 1)
    if (ch == open_ch) d++
    else if (ch == close_ch && --d == 0) return i
  }
  return 0
}

function blank_span(s, start_idx, end_idx,    mid) {
  if (end_idx < start_idx) return s
  mid = substr(s, start_idx, end_idx - start_idx + 1)
  gsub(/[^\n]/, " ", mid)
  return substr(s, 1, start_idx - 1) mid substr(s, end_idx + 1)
}

function join_lines_with_offsets(lines_arr, n_lines, line_start,    i, b, chunk, total, n_chunks, chunks, pos) {
  delete line_start
  if (n_lines <= 0) return ""
  pos = 1; n_chunks = 0; chunk = ""
  for (i = 1; i <= n_lines; i++) {
    line_start[i] = pos
    pos += length(lines_arr[i]) + 1
    if ((i - 1) % 64 == 0) {
      if (i > 1) { n_chunks++; chunks[n_chunks] = chunk }
      chunk = lines_arr[i]
    } else {
      chunk = chunk "\n" lines_arr[i]
    }
  }
  n_chunks++; chunks[n_chunks] = chunk
  total = chunks[1]
  for (b = 2; b <= n_chunks; b++) total = total "\n" chunks[b]
  return total
}

function offset_to_line(pos, line_start, n_lines,    lo, hi, mid) {
  lo = 1; hi = n_lines
  while (lo < hi) {
    mid = int((lo + hi + 1) / 2)
    if (line_start[mid] <= pos) lo = mid
    else hi = mid - 1
  }
  return lo
}

function is_reserved_non_field_kw(tok) {
  return (tok == "if" || tok == "else" || tok == "while" || tok == "for" ||
          tok == "loop" || tok == "match" || tok == "return" || tok == "break" ||
          tok == "continue" || tok == "let" || tok == "defer" || tok == "errdefer" ||
          tok == "fail" || tok == "try" || tok == "catch" || tok == "provide" ||
          tok == "assert" || tok == "true" || tok == "false" || tok == "fn" ||
          tok == "pub" || tok == "priv" || tok == "struct" || tok == "enum" ||
          tok == "trait" || tok == "impl" || tok == "service" || tok == "layer" ||
          tok == "bundle" || tok == "const" || tok == "type" || tok == "namespace" ||
          tok == "needs" || tok == "fails" || tok == "requires" || tok == "ensures" ||
          tok == "where" || tok == "in" || tok == "is" || tok == "mut" ||
          tok == "move" || tok == "view" || tok == "_")
}

function is_two_char_op(two) {
  return (two == "&&" || two == "||" || two == "==" || two == "!=" || two == "<=" ||
          two == ">=" || two == "<<" || two == ">>" || two == "+=" || two == "-=" ||
          two == "*=" || two == "/=" || two == "%=" || two == "&=" || two == "|=" ||
          two == "^=" || two == "->" || two == "=>")
}

function is_valid_brace_pattern_item(raw_item, allow_empty,    item, n, k, ch, fname, rest) {
  item = trim(raw_item)
  if (item == "") return allow_empty
  if (item == "..") return 1
  if (substr(item, 1, 3) == "mut" && substr(item, 4, 1) ~ /[ \t\r\n]/) item = trim(substr(item, 4))
  else if (substr(item, 1, 4) == "move" && substr(item, 5, 1) ~ /[ \t\r\n]/) item = trim(substr(item, 5))
  n = length(item)
  if (n == 0) return 0
  k = 1; ch = substr(item, 1, 1)
  if (ch == "r" && substr(item, 2, 1) == "#" && substr(item, 3, 1) ~ /[A-Za-z_]/) k = 3
  else if (ch !~ /[A-Za-z_]/) return 0
  while (k <= n && substr(item, k, 1) ~ /[A-Za-z0-9_]/) k++
  fname = substr(item, 1, k - 1)
  if (is_reserved_non_field_kw(fname)) return 0
  rest = trim(substr(item, k))
  if (rest == "") return 1
  if (substr(rest, 1, 1) != ":") return 0
  rest = trim(substr(rest, 2))
  if (rest == "" || index(rest, "=>") > 0) return 0
  if (rest ~ /(^|[^A-Za-z0-9_.#])(if|else|while|for|loop|match|return|break|continue|let|defer|errdefer|fail|try|catch|provide|assert)([^A-Za-z0-9_]|$)/) return 0
  return 1
}

function looks_like_brace_pattern(inner,    trimmed, n, i, ch, d, p, b, seg, seen_any) {
  trimmed = trim(inner)
  if (trimmed == "") return 1
  if (index(trimmed, ";") > 0) return 0
  n = length(trimmed); d = 0; p = 0; b = 0; seg = ""; seen_any = 0
  for (i = 1; i <= n; i++) {
    ch = substr(trimmed, i, 1)
    if (ch == "{") { d++; seg = seg ch; continue }
    if (ch == "}") { if (d == 0) return 0; d--; seg = seg ch; continue }
    if (ch == "(") { p++; seg = seg ch; continue }
    if (ch == ")") { if (p == 0) return 0; p--; seg = seg ch; continue }
    if (ch == "[") { b++; seg = seg ch; continue }
    if (ch == "]") { if (b == 0) return 0; b--; seg = seg ch; continue }
    if (ch == "," && d == 0 && p == 0 && b == 0) {
      if (!is_valid_brace_pattern_item(seg, 0)) return 0
      seen_any = 1; seg = ""
    } else {
      seg = seg ch
    }
  }
  return (d == 0 && p == 0 && b == 0 && is_valid_brace_pattern_item(seg, seen_any))
}

function is_is_pattern_post_brace_ok(text, after_idx, is_empty_pat,    n, k, ch, two) {
  n = length(text); k = after_idx
  if (is_empty_pat) {
    while (k <= n && (substr(text, k, 1) == " " || substr(text, k, 1) == "\t" || substr(text, k, 1) == "\r")) k++
    if (k <= n && substr(text, k, 1) == "{") return 1
    while (k <= n && substr(text, k, 1) ~ /[ \t\r\n]/) k++
  } else {
    while (k <= n && substr(text, k, 1) ~ /[ \t\r\n]/) k++
    if (k <= n && substr(text, k, 1) == "{") return 1
  }
  if (k > n) return 0
  ch = substr(text, k, 1); two = substr(text, k, 2)
  if (two == "&&" || two == "||" || two == "==" || two == "!=" || two == "??") return 1
  if (ch == "|" && two != "|=") return 1
  if (two == "is" && substr(text, k + 2, 1) !~ /[A-Za-z0-9_]/) return 1
  return 0
}

function skip_loop_expr(text, start_idx,    n, k, p_end, b_close) {
  n = length(text); k = start_idx
  while (k <= n && substr(text, k, 1) ~ /[ \t\r\n]/) k++
  if (k <= n && substr(text, k, 1) == "(") {
    p_end = find_matching_delim(text, k, "(", ")")
    if (p_end == 0) return 0
    k = p_end + 1
    while (k <= n && substr(text, k, 1) ~ /[ \t\r\n]/) k++
  }
  if (k > n || substr(text, k, 1) != "{") return 0
  b_close = find_matching_delim(text, k, "{", "}")
  return (b_close > 0 ? b_close + 1 : 0)
}

function skip_if_expr(text, start_idx,    n, b_open, b_close, k) {
  n = length(text)
  b_open = parse_header_expr(text, start_idx)
  if (b_open == 0) return 0
  b_close = find_matching_delim(text, b_open, "{", "}")
  if (b_close == 0) return 0
  while (1) {
    k = b_close + 1
    while (k <= n && substr(text, k, 1) ~ /[ \t\r\n]/) k++
    if (substr(text, k, 4) != "else" || substr(text, k + 4, 1) ~ /[A-Za-z0-9_]/) return b_close + 1
    k += 4
    while (k <= n && substr(text, k, 1) ~ /[ \t\r\n]/) k++
    if (substr(text, k, 2) == "if" && substr(text, k + 2, 1) !~ /[A-Za-z0-9_]/) {
      b_open = parse_header_expr(text, k + 2)
      if (b_open == 0) return 0
      b_close = find_matching_delim(text, b_open, "{", "}")
      if (b_close == 0) return 0
      continue
    }
    if (substr(text, k, 1) == "{") {
      b_close = find_matching_delim(text, k, "{", "}")
      return (b_close > 0 ? b_close + 1 : 0)
    }
    return 0
  }
}

function skip_braced_control_expr(text, limit, tok, pos,    c1, c2) {
  if (tok == "catch") {
    while (pos <= limit && substr(text, pos, 1) ~ /[ \t\r\n]/) pos++
    if (pos > limit || substr(text, pos, 1) != "{") return 0
    c1 = find_matching_delim(text, pos, "{", "}")
    return (c1 > 0 && c1 <= limit ? c1 + 1 : 0)
  }
  if (tok == "provide") {
    while (pos <= limit && substr(text, pos, 1) ~ /[ \t\r\n]/) pos++
    if (pos > limit || substr(text, pos, 1) != "{") return 0
    c1 = find_matching_delim(text, pos, "{", "}")
    if (c1 == 0 || c1 > limit) return 0
    pos = c1 + 1
    while (pos <= limit && substr(text, pos, 1) ~ /[ \t\r\n]/) pos++
    if (pos > limit || substr(text, pos, 1) != "{") return 0
    c2 = find_matching_delim(text, pos, "{", "}")
    return (c2 > 0 && c2 <= limit ? c2 + 1 : 0)
  }
  if (tok == "if") {
    c1 = skip_if_expr(text, pos)
    return (c1 > 0 && c1 - 1 <= limit ? c1 : 0)
  }
  if (tok == "match") {
    c1 = parse_header_expr(text, pos)
    if (c1 == 0 || c1 > limit) return 0
    c2 = find_matching_delim(text, c1, "{", "}")
    return (c2 > 0 && c2 <= limit ? c2 + 1 : 0)
  }
  if (tok == "loop") {
    c1 = skip_loop_expr(text, pos)
    return (c1 > 0 && c1 - 1 <= limit ? c1 : 0)
  }
  return -1
}

# Blood 0.0.25 no-struct-literal header expression parser (`if`, `while`, `for`
# post-`in`, and `match` scrutinees). Returns the 1-based offset of the header
# body's opening `{` (or 0 if malformed).
function parse_header_expr(text, start_idx,    n, pos, expect_operand, in_is_pattern, after_variant_path, prev_dot, ch, two, three, close_idx, inner, tok_start, tok, was_dot, ctrl_end) {
  n = length(text); pos = start_idx
  expect_operand = 1; in_is_pattern = 0; after_variant_path = 0; prev_dot = 0

  while (pos <= n) {
    while (pos <= n && substr(text, pos, 1) ~ /[ \t\r\n]/) pos++
    if (pos > n) return 0
    ch = substr(text, pos, 1)
    if (ch == ";" || ch == "}" || ch == ")" || ch == "]") return 0

    if (ch == "(" || ch == "[") {
      close_idx = find_matching_delim(text, pos, ch, (ch == "(" ? ")" : "]"))
      if (close_idx == 0) return 0
      pos = close_idx + 1; expect_operand = 0; after_variant_path = 0; prev_dot = 0; continue
    }
    if (ch == "{") {
      if (expect_operand == 1) {
        close_idx = find_matching_delim(text, pos, "{", "}")
        if (close_idx == 0) return 0
        pos = close_idx + 1; expect_operand = 0; after_variant_path = 0; prev_dot = 0; continue
      }
      if (in_is_pattern == 1 && after_variant_path == 1) {
        close_idx = find_matching_delim(text, pos, "{", "}")
        if (close_idx == 0) return 0
        inner = substr(text, pos + 1, close_idx - pos - 1)
        if (looks_like_brace_pattern(inner) && is_is_pattern_post_brace_ok(text, close_idx + 1, trim(inner) == "")) {
          pos = close_idx + 1; expect_operand = 0; after_variant_path = 0; prev_dot = 0; continue
        }
      }
      return pos
    }
    if (ch ~ /[0-9]/) {
      pos++
      while (pos <= n && substr(text, pos, 1) ~ /[A-Za-z0-9_]/) pos++
      expect_operand = 0; after_variant_path = 0; prev_dot = 0; continue
    }
    if ((ch == "r" && substr(text, pos + 1, 1) == "#" && substr(text, pos + 2, 1) ~ /[A-Za-z_]/) || ch ~ /[A-Za-z_]/) {
      tok_start = pos
      if (ch == "r" && substr(text, pos + 1, 1) == "#") pos += 2
      while (pos <= n && substr(text, pos, 1) ~ /[A-Za-z0-9_]/) pos++
      tok = substr(text, tok_start, pos - tok_start)
      was_dot = prev_dot; prev_dot = 0
      if (!was_dot) {
        ctrl_end = skip_braced_control_expr(text, n, tok, pos)
        if (ctrl_end == 0) return 0
        if (ctrl_end > 0) {
          pos = ctrl_end; expect_operand = 0; in_is_pattern = 0; after_variant_path = 0; continue
        }
        if (tok == "try" || tok == "mut" || tok == "move" || tok == "view") {
          expect_operand = 1; in_is_pattern = 0; after_variant_path = 0; continue
        }
        if (tok == "is") {
          expect_operand = 1; in_is_pattern = 1; after_variant_path = 0; continue
        }
        if (tok == "true" || tok == "false" || tok == "_") {
          expect_operand = 0; after_variant_path = 0; continue
        }
      }
      expect_operand = 0; after_variant_path = (in_is_pattern ? 1 : 0); continue
    }

    two = substr(text, pos, 2); three = substr(text, pos, 3)
    if (ch == "?") {
      if (two == "??") { pos += 2; expect_operand = 1 } else { pos++; expect_operand = 0 }
      in_is_pattern = 0; after_variant_path = 0; prev_dot = 0; continue
    }
    if (ch == ".") {
      if (three == "..=") { pos += 3; in_is_pattern = 0; prev_dot = 0 }
      else if (two == "..") { pos += 2; in_is_pattern = 0; prev_dot = 0 }
      else { pos++; prev_dot = 1 }
      expect_operand = 1; after_variant_path = 0; continue
    }
    if (ch == "|") {
      if (two == "||" || two == "|=") { pos += 2; in_is_pattern = 0 } else { pos++ }
      expect_operand = 1; after_variant_path = 0; prev_dot = 0; continue
    }
    if (ch == "<" && in_is_pattern == 1 && after_variant_path == 1) {
      close_idx = find_matching_delim(text, pos, "<", ">")
      if (close_idx > 0) {
        pos = close_idx + 1; expect_operand = 0; after_variant_path = 1; prev_dot = 0; continue
      }
    }
    if (three == "<<=" || three == ">>=") pos += 3
    else if (is_two_char_op(two)) pos += 2
    else pos++
    expect_operand = 1; in_is_pattern = 0; after_variant_path = 0; prev_dot = 0
  }
  return 0
}

# Locate `(pub|priv)? fn <fn_name>(...) ... { <body> }` starting at or after
# `start_pos`, skipping generic params and `needs`/`fails`/`requires`/`ensures`
# clause braces (and skipping bodyless trait declarations).
function find_fn_body_bounds(text, fn_name, start_pos, out_bounds,    n, pos, rel_re, sub_txt, fn_hit, tail_ch, idx, g_close, p_open, p_close, k, p, b, ch, sig_prefix, c_close, b_close) {
  delete out_bounds
  n = length(text); pos = start_pos
  rel_re = "(^|[^A-Za-z0-9_.#])(pub[ \t\r\n]+|priv[ \t\r\n]+)?fn[ \t\r\n]+" fn_name "[ \t\r\n]*(<|\\()"
  while (pos <= n) {
    sub_txt = substr(text, pos)
    if (!match(sub_txt, rel_re)) return 0
    fn_hit = pos + RSTART - 1; idx = fn_hit + RLENGTH - 1; tail_ch = substr(text, idx, 1)
    if (tail_ch == "<") {
      g_close = find_matching_delim(text, idx, "<", ">")
      if (g_close == 0) return 0
      p_open = g_close + 1
      while (p_open <= n && substr(text, p_open, 1) ~ /[ \t\r\n]/) p_open++
      if (substr(text, p_open, 1) != "(") { pos = idx + 1; continue }
    } else {
      p_open = idx
    }
    p_close = find_matching_delim(text, p_open, "(", ")")
    if (p_close == 0) return 0

    p = 0; b = 0; b_close = 0
    for (k = p_close + 1; k <= n; k++) {
      ch = substr(text, k, 1)
      if (ch == "(") p++
      else if (ch == ")") { if (p == 0) break; p-- }
      else if (ch == "[") b++
      else if (ch == "]") { if (b == 0) break; b-- }
      else if (p == 0 && b == 0) {
        if (ch == ";" || ch == "}") break
        sig_prefix = substr(text, p_close + 1, k - p_close - 1)
        if (sig_prefix ~ /(^|[^A-Za-z0-9_.#])(pub|priv|test|struct|enum|trait|layer)[ \t\r\n]/ ||
            sig_prefix ~ /(^|[^A-Za-z0-9_.#])fn[ \t\r\n]+[A-Za-z_]/) break
        if (ch == "{") {
          if (sig_prefix ~ /(^|[^A-Za-z0-9_.#])(needs|fails|requires|ensures)[ \t\r\n]*$/) {
            c_close = find_matching_delim(text, k, "{", "}")
            if (c_close == 0) return 0
            k = c_close; p_close = c_close; continue
          }
          b_close = find_matching_delim(text, k, "{", "}")
          if (b_close == 0) return 0
          out_bounds["fn_start"] = fn_hit; out_bounds["open"] = k; out_bounds["close"] = b_close
          return 1
        }
      }
    }
    pos = p_close + 1
  }
  return 0
}
AWK_EOF

# ----------------------------------------------------------------------------
# Layer 1: Complete enum-field destructuring & forwarding on rebuilders
# ----------------------------------------------------------------------------

check_enum_rebuilder() {
  local activation_file="$1"
  local enum_name="$2"
  local target_file="$3"
  local fn_name="$4"
  local rel_target="$5"

  [ -s "${activation_file}" ] || die "missing or empty activation definition: ${activation_file}"
  [ -s "${target_file}" ] || die "missing or empty rebuilder file: ${target_file}"

  local findings
  findings="$(
    awk -v enum_name="${enum_name}" -v fn_name="${fn_name}" -v rel_target="${rel_target}" "
      ${AWK_SHARED_LIB}
    "'
      function record_field_token(raw_tok, out,    tok, fname) {
        tok = trim(raw_tok)
        if (tok == "") return 0
        if (tok ~ /^\.\./) { out[".."] = 1; return 0 }
        if (tok ~ /^(mut[ \t\r\n]+|move[ \t\r\n]+)?[A-Za-z_][A-Za-z0-9_]*([ \t\r\n]*:|$)/) {
          sub(/^(mut[ \t\r\n]+|move[ \t\r\n]+)/, "", tok)
          match(tok, /^[A-Za-z_][A-Za-z0-9_]*/)
          fname = substr(tok, RSTART, RLENGTH)
          out[fname] = 1
          return 1
        }
        return 0
      }

      function extract_brace_fields(block, out,    n, i, ch, depth, paren, bracket, tok, count) {
        delete out
        count = 0; depth = 0; paren = 0; bracket = 0; tok = ""; n = length(block)
        for (i = 1; i <= n; i++) {
          ch = substr(block, i, 1)
          if (ch == "{") { depth++; tok = tok ch; continue }
          if (ch == "}") { if (depth > 0) depth--; tok = tok ch; continue }
          if (ch == "(") { paren++; tok = tok ch; continue }
          if (ch == ")") { if (paren > 0) paren--; tok = tok ch; continue }
          if (ch == "[") { bracket++; tok = tok ch; continue }
          if (ch == "]") { if (bracket > 0) bracket--; tok = tok ch; continue }
          if (ch == "," && depth == 0 && paren == 0 && bracket == 0) {
            count += record_field_token(tok, out); tok = ""
          } else {
            tok = tok ch
          }
        }
        return count + record_field_token(tok, out)
      }

      function record_declared_variant_field(vname, raw_tok,    fp, fname) {
        fp = trim(raw_tok)
        if (fp ~ /^[a-z_][A-Za-z0-9_]*[ \t]*:/) {
          fname = fp; sub(/[ \t]*:.*$/, "", fname)
          if (!((vname SUBSEP fname) in variant_fields)) {
            variant_has_fields[vname] = 1
            variant_fields[vname, fname] = 1
            variant_field_list[vname] = (variant_field_list[vname] == "" ? fname : variant_field_list[vname] " " fname)
          }
        }
      }

      function parse_enum_variants(act_text,    re, sub_txt, e_open, e_close, body, pos, vpos, b_open, b_close, vname, vbody, n, i, ch, d, p, b, a, tok) {
        re = "(^|[^A-Za-z0-9_.#])pub[ \t\r\n]+enum[ \t\r\n]+" enum_name "[ \t\r\n]*\\{"
        if (!match(act_text, re)) { printf "failed to locate pub enum %s body\n", enum_name; return 0 }
        e_open = RSTART + RLENGTH - 1
        e_close = find_matching_delim(act_text, e_open, "{", "}")
        if (e_close == 0) { printf "failed to locate closing brace for pub enum %s\n", enum_name; return 0 }
        body = substr(act_text, e_open + 1, e_close - e_open - 1)
        pos = 1
        while (pos <= length(body)) {
          sub_txt = substr(body, pos)
          if (!match(sub_txt, /[A-Z][A-Za-z0-9_]*[ \t\r\n]*\{/)) break
          vpos = pos + RSTART - 1; b_open = vpos + RLENGTH - 1
          vname = substr(body, vpos, RLENGTH); sub(/[ \t\r\n]*\{$/, "", vname)
          b_close = find_matching_delim(body, b_open, "{", "}")
          if (b_close == 0) break
          vbody = substr(body, b_open + 1, b_close - b_open - 1)
          n = length(vbody); d = 0; p = 0; b = 0; a = 0; tok = ""
          for (i = 1; i <= n; i++) {
            ch = substr(vbody, i, 1)
            if (ch == "{") { d++; tok = tok ch; continue }
            if (ch == "}") { if (d > 0) d--; tok = tok ch; continue }
            if (ch == "(") { p++; tok = tok ch; continue }
            if (ch == ")") { if (p > 0) p--; tok = tok ch; continue }
            if (ch == "[") { b++; tok = tok ch; continue }
            if (ch == "]") { if (b > 0) b--; tok = tok ch; continue }
            if (ch == "<") { a++; tok = tok ch; continue }
            if (ch == ">") { if (a > 0) a--; tok = tok ch; continue }
            if ((ch == "," || ch == "\n") && d == 0 && p == 0 && b == 0 && a == 0) {
              record_declared_variant_field(vname, tok); tok = ""
            } else {
              tok = tok ch
            }
          }
          record_declared_variant_field(vname, tok)
          pos = b_close + 1
        }
        return 1
      }

      function find_next_variant_block_in_span(s, start_idx, end_idx, info,    cur, sub_txt, vpos, b_open, b_close, vname, prev_ch, p_start, qual_prefix, before_ch, kind) {
        delete info
        cur = start_idx
        while (cur <= end_idx) {
          sub_txt = substr(s, cur, end_idx - cur + 1)
          if (!match(sub_txt, /[A-Z][A-Za-z0-9_]*[ \t\r\n]*\{/)) return 0
          vpos = cur + RSTART - 1; b_open = vpos + RLENGTH - 1
          vname = substr(s, vpos, RLENGTH); sub(/[ \t\r\n]*\{$/, "", vname)
          if ((vpos > 1 && substr(s, vpos - 1, 1) ~ /[A-Za-z0-9_]/) || !(vname in variant_has_fields)) {
            cur = vpos + length(vname); continue
          }
          prev_ch = (vpos > 1 ? substr(s, vpos - 1, 1) : "")
          kind = ""; p_start = vpos
          if (prev_ch == ".") {
            p_start = vpos - 1
            while (p_start > 1 && substr(s, p_start - 1, 1) ~ /[A-Za-z0-9_.]/) p_start--
            qual_prefix = substr(s, p_start, (vpos - 1) - p_start)
            before_ch = (p_start > 1 ? substr(s, p_start - 1, 1) : "")
            if (qual_prefix == "" && before_ch !~ /[)\]]/) kind = "shorthand"
            else if (qual_prefix ~ ("(^|\\.)" enum_name "$") && before_ch !~ /[)\]]/) kind = "qualified"
          } else if (prev_ch != "#") {
            kind = "bare"
          }
          if (kind == "") { cur = vpos + length(vname); continue }
          b_close = find_matching_delim(s, b_open, "{", "}")
          if (b_close == 0 || b_close > end_idx) return 0
          info["vname"] = vname; info["kind"] = kind; info["prefix_start"] = p_start
          info["open"] = b_open; info["close"] = b_close
          return 1
        }
        return 0
      }

      function find_generic_angle_close(s, open_idx, limit,    i, d, ch, after_k) {
        if (substr(s, open_idx, 1) != "<") return 0
        d = 1
        for (i = open_idx + 1; i <= limit; i++) {
          ch = substr(s, i, 1)
          if (ch == "<") { d++; continue }
          if (ch == ">") {
            if (--d == 0) {
              after_k = i + 1
              while (after_k <= limit && substr(s, after_k, 1) ~ /[ \t\r\n]/) after_k++
              return (after_k <= limit && substr(s, after_k, 1) ~ /[(.{]/ ? i : 0)
            }
            continue
          }
          if (ch !~ /[A-Za-z0-9_., \t\r\n\[\]()\->?:]/) return 0
        }
        return 0
      }

      function has_top_level_sep_after_pipe(s, from_idx, limit,    i, ch, d, p, b) {
        d = 0; p = 0; b = 0
        for (i = from_idx; i <= limit; i++) {
          ch = substr(s, i, 1)
          if (ch == "{") d++
          else if (ch == "}") { if (d > 0) d-- }
          else if (ch == "(") p++
          else if (ch == ")") { if (p > 0) p-- }
          else if (ch == "[") b++
          else if (ch == "]") { if (b > 0) b-- }
          else if (d == 0 && p == 0 && b == 0 && (ch == "\n" || ch == ",")) return 1
        }
        return 0
      }

      function can_continue_rhs_after_newline(s, pos, limit,    ch, next_ch, two) {
        if (pos > limit) return 0
        ch = substr(s, pos, 1); next_ch = (pos < limit ? substr(s, pos + 1, 1) : ""); two = substr(s, pos, 2)
        if (substr(s, pos, 5) == "catch" && substr(s, pos + 5, 1) !~ /[A-Za-z0-9_]/) return 1
        if (two == "is" && substr(s, pos + 2, 1) !~ /[A-Za-z0-9_]/) return 1
        if ((ch == "." && next_ch ~ /[a-z_0-9]/) || ch == "?") return 1
        if (ch == "+" || ch == "*" || ch == "/" || ch == "%" || ch == "&" ||
            ch == "^" || ch == "<" || ch == ">" || ch == "=") return 1
        if (two == "!=" || two == "||" || two == "|=") return 1
        if (ch == "-" && (next_ch == "=" || next_ch ~ /[ \t\r\n]/)) return 1
        if (ch == "|") return has_top_level_sep_after_pipe(s, pos + 1, limit)
        return 0
      }

      # Scan `<rhs_expr>` inside `s[rhs_start .. limit]` to its exact Blood 0.0.25
      # boundary (honoring both `,` and newline-separated match arms).
      function scan_arm_rhs_boundary(s, rhs_start, limit, out_split,    pos, expect_operand, prev_dot, last_end, crossed_nl, ch, two, three, close_idx, tok_start, tok, was_dot, rest_k, g_close) {
        delete out_split
        pos = rhs_start; expect_operand = 1; prev_dot = 0; last_end = rhs_start - 1

        while (pos <= limit) {
          crossed_nl = 0
          while (pos <= limit && substr(s, pos, 1) ~ /[ \t\r\n]/) {
            if (substr(s, pos, 1) == "\n") crossed_nl = 1
            pos++
          }
          if (pos > limit) break
          ch = substr(s, pos, 1)
          if (ch == "," && expect_operand == 0) {
            out_split["rhs_end"] = last_end; out_split["next_start"] = pos + 1; return
          }
          if (expect_operand == 0 && crossed_nl == 1 && !can_continue_rhs_after_newline(s, pos, limit)) {
            out_split["rhs_end"] = last_end; out_split["next_start"] = pos; return
          }

          if (ch == "(" || ch == "[" || ch == "{") {
            close_idx = find_matching_delim(s, pos, ch, (ch == "(" ? ")" : (ch == "[" ? "]" : "}")))
            if (close_idx == 0 || close_idx > limit) break
            last_end = close_idx; pos = close_idx + 1; expect_operand = 0; prev_dot = 0; continue
          }
          if (ch ~ /[0-9]/) {
            pos++
            while (pos <= limit && substr(s, pos, 1) ~ /[A-Za-z0-9_]/) pos++
            last_end = pos - 1; expect_operand = 0; prev_dot = 0; continue
          }
          if ((ch == "r" && substr(s, pos + 1, 1) == "#" && substr(s, pos + 2, 1) ~ /[A-Za-z_]/) || ch ~ /[A-Za-z_]/) {
            tok_start = pos
            if (ch == "r" && substr(s, pos + 1, 1) == "#") pos += 2
            while (pos <= limit && substr(s, pos, 1) ~ /[A-Za-z0-9_]/) pos++
            tok = substr(s, tok_start, pos - tok_start)
            was_dot = prev_dot; prev_dot = 0
            if (!was_dot) {
              close_idx = skip_braced_control_expr(s, limit, tok, pos)
              if (close_idx == 0) break
              if (close_idx > 0) { pos = close_idx; last_end = pos - 1; expect_operand = 0; continue }
              if (tok == "return" || tok == "break") {
                rest_k = pos
                while (rest_k <= limit && (substr(s, rest_k, 1) == " " || substr(s, rest_k, 1) == "\t" || substr(s, rest_k, 1) == "\r")) rest_k++
                expect_operand = (rest_k > limit || substr(s, rest_k, 1) == "\n" || substr(s, rest_k, 1) == "," ? 0 : 1)
                last_end = pos - 1; continue
              }
              if (tok == "try" || tok == "mut" || tok == "move" || tok == "view" || tok == "fail" || tok == "is") {
                last_end = pos - 1; expect_operand = 1; continue
              }
            }
            if (pos <= limit && substr(s, pos, 1) == "<") {
              g_close = find_generic_angle_close(s, pos, limit)
              if (g_close > 0) pos = g_close + 1
            }
            last_end = pos - 1; expect_operand = 0; continue
          }

          two = substr(s, pos, 2); three = substr(s, pos, 3)
          if (ch == "?") {
            if (two == "??") { pos += 2; expect_operand = 1 } else { pos++; expect_operand = 0 }
            last_end = pos - 1; prev_dot = 0; continue
          }
          if (ch == ".") {
            if (three == "..=") { pos += 3; prev_dot = 0 }
            else if (two == "..") { pos += 2; prev_dot = 0 }
            else { pos++; prev_dot = 1 }
            last_end = pos - 1; expect_operand = 1; continue
          }
          if (three == "<<=" || three == ">>=") pos += 3
          else if (is_two_char_op(two) && two != "=>") pos += 2
          else pos++
          last_end = pos - 1; expect_operand = 1; prev_dot = 0
        }

        out_split["rhs_end"] = last_end
        out_split["next_start"] = limit + 1
      }

      function find_top_level_guard_if(s, from_idx, to_idx,    i, ch, d, p, b) {
        d = 0; p = 0; b = 0
        for (i = from_idx; i <= to_idx; i++) {
          ch = substr(s, i, 1)
          if (ch == "{") d++
          else if (ch == "}") { if (d > 0) d-- }
          else if (ch == "(") p++
          else if (ch == ")") { if (p > 0) p-- }
          else if (ch == "[") b++
          else if (ch == "]") { if (b > 0) b-- }
          else if (d == 0 && p == 0 && b == 0 && i + 1 <= to_idx && substr(s, i, 2) == "if" &&
                   (i == from_idx || substr(s, i - 1, 1) !~ /[A-Za-z0-9_.#]/) &&
                   (i + 2 > to_idx || substr(s, i + 2, 1) !~ /[A-Za-z0-9_]/)) {
            return i
          }
        }
        return 0
      }

      function segment_match_arms(s, body_start, body_end,    i, ch, d, p, b, n_arrows, arrows, idx, cur_arm_start, next_arm_start, lhs_limit, guard_if, lhs_end, rhs_start, rhs_end, split_info) {
        n_arrows = 0; d = 0; p = 0; b = 0
        for (i = body_start; i <= body_end; i++) {
          ch = substr(s, i, 1)
          if (ch == "{") d++
          else if (ch == "}") { if (d > 0) d-- }
          else if (ch == "(") p++
          else if (ch == ")") { if (p > 0) p-- }
          else if (ch == "[") b++
          else if (ch == "]") { if (b > 0) b-- }
          else if (d == 0 && p == 0 && b == 0 && i < body_end && substr(s, i, 2) == "=>") {
            arrows[++n_arrows] = i; i++
          }
        }
        if (n_arrows == 0) return

        cur_arm_start = body_start
        for (idx = 1; idx <= n_arrows; idx++) {
          lhs_limit = arrows[idx] - 1
          guard_if = find_top_level_guard_if(s, cur_arm_start, lhs_limit)
          lhs_end = (guard_if > 0 ? guard_if - 1 : lhs_limit)
          rhs_start = arrows[idx] + 2
          if (idx < n_arrows) {
            scan_arm_rhs_boundary(s, rhs_start, arrows[idx + 1] - 1, split_info)
            rhs_end = split_info["rhs_end"]; next_arm_start = split_info["next_start"]
          } else {
            rhs_end = body_end
            while (rhs_end >= rhs_start && substr(s, rhs_end, 1) ~ /[ \t\r\n]/) rhs_end--
            if (rhs_end >= rhs_start && substr(s, rhs_end, 1) == ",") rhs_end--
            next_arm_start = body_end + 1
          }
          total_arms++
          arm_lhs_s[total_arms] = cur_arm_start; arm_lhs_e[total_arms] = lhs_end
          arm_rhs_s[total_arms] = rhs_start; arm_rhs_e[total_arms] = rhs_end
          cur_arm_start = next_arm_start
        }
      }

      function discover_all_match_arms(s,    n, pos, m_end, m_open, m_close) {
        total_arms = 0; n = length(s); pos = 1
        while (pos <= n) {
          if (substr(s, pos, 5) == "match" &&
              (pos == 1 || substr(s, pos - 1, 1) !~ /[A-Za-z0-9_.#]/) &&
              substr(s, pos + 5, 1) !~ /[A-Za-z0-9_]/) {
            m_end = pos + 5
            m_open = parse_header_expr(s, m_end)
            if (m_open > 0) {
              m_close = find_matching_delim(s, m_open, "{", "}")
              if (m_close > m_open) segment_match_arms(s, m_open + 1, m_close - 1)
            }
            pos = m_end; continue
          }
          pos++
        }
      }

      function is_inline_pattern_context(s, p_start,    look_start, prefix) {
        look_start = (p_start > 64 ? p_start - 64 : 1)
        prefix = substr(s, look_start, p_start - look_start)
        return (prefix ~ /(^|[^A-Za-z0-9_.#])(is|let)[ \t\r\n(|]*$/)
      }

      function validate_pattern_fields(vname, pat_block,    pat_fields, n_req, req_arr, ri, rf) {
        extract_brace_fields(pat_block, pat_fields)
        if (".." in pat_fields) {
          printf "%s (%s): pattern for %s.%s uses `..` wildcard (must bind every field explicitly)\n",
            rel_target, fn_name, enum_name, vname
        }
        n_req = split(variant_field_list[vname], req_arr, " ")
        for (ri = 1; ri <= n_req; ri++) {
          rf = req_arr[ri]
          if (!(rf in pat_fields)) {
            printf "%s (%s): pattern for %s.%s omits declared field `%s`\n",
              rel_target, fn_name, enum_name, vname, rf
          }
        }
      }

      function validate_constructor_fields(vname, ctor_block,    ctor_fields, n_req, req_arr, ri, rf) {
        extract_brace_fields(ctor_block, ctor_fields)
        if (".." in ctor_fields) {
          printf "%s (%s): constructor for %s.%s uses `..` spread (must supply every field explicitly)\n",
            rel_target, fn_name, enum_name, vname
        }
        n_req = split(variant_field_list[vname], req_arr, " ")
        for (ri = 1; ri <= n_req; ri++) {
          rf = req_arr[ri]
          if (!(rf in ctor_fields)) {
            printf "%s (%s): constructor for %s.%s omits declared field `%s`\n",
              rel_target, fn_name, enum_name, vname, rf
          }
        }
      }

      BEGIN { lex_reset(); act_lines_n = 0; tgt_lines_n = 0 }
      FNR == NR { act_lines_n++; act_lines[act_lines_n] = sanitize_line($0); next }
      FNR == 1 { lex_reset() }
      { tgt_lines_n++; tgt_lines[tgt_lines_n] = sanitize_line($0) }

      END {
        act_text = join_lines_with_offsets(act_lines, act_lines_n, act_offsets)
        if (!parse_enum_variants(act_text)) exit 0
        tgt_text = join_lines_with_offsets(tgt_lines, tgt_lines_n, tgt_offsets)
        if (!find_fn_body_bounds(tgt_text, fn_name, 1, fn_bounds)) {
          printf "%s: failed to locate function %s\n", rel_target, fn_name
          exit 0
        }
        fn_body = substr(tgt_text, fn_bounds["open"] + 1, fn_bounds["close"] - fn_bounds["open"] - 1)
        fn_len = length(fn_body)

        discover_all_match_arms(fn_body)

        arms_checked = 0; req_count = 0
        for (a = 1; a <= total_arms; a++) {
          scan_pos = arm_lhs_s[a]
          while (find_next_variant_block_in_span(fn_body, scan_pos, arm_lhs_e[a], info)) {
            vname = info["vname"]; b_open = info["open"]; b_close = info["close"]
            is_match_lhs_pat[b_open] = 1
            arms_checked++
            validate_pattern_fields(vname, substr(fn_body, b_open + 1, b_close - b_open - 1))
            if (!((a SUBSEP vname) in arm_seen_vname)) {
              arm_seen_vname[a, vname] = 1
              req_count++; req_arm[req_count] = a; req_vname[req_count] = vname
            }
            scan_pos = b_open + 1
          }
        }

        ctor_count = 0; scan_pos = 1
        while (find_next_variant_block_in_span(fn_body, scan_pos, fn_len, info)) {
          b_open = info["open"]; b_close = info["close"]; vname = info["vname"]
          if (!(b_open in is_match_lhs_pat)) {
            block = substr(fn_body, b_open + 1, b_close - b_open - 1)
            if (is_inline_pattern_context(fn_body, info["prefix_start"])) {
              validate_pattern_fields(vname, block)
            } else if (info["kind"] != "bare") {
              validate_constructor_fields(vname, block)
              ctor_count++; ctor_open[ctor_count] = b_open; ctor_close[ctor_count] = b_close; ctor_vname[ctor_count] = vname
            }
          }
          scan_pos = b_open + 1
        }

        for (r = 1; r <= req_count; r++) {
          a = req_arm[r]; vname = req_vname[r]; found_ctor = 0
          for (c = 1; c <= ctor_count; c++) {
            if (ctor_vname[c] == vname && ctor_open[c] >= arm_rhs_s[a] && ctor_close[c] <= arm_rhs_e[a]) {
              found_ctor = 1; break
            }
          }
          if (!found_ctor) {
            printf "%s (%s): match arm for %s.%s does not reconstruct %s.%s\n",
              rel_target, fn_name, enum_name, vname, enum_name, vname
          }
        }

        if (arms_checked == 0) {
          printf "%s (%s): found zero %s rebuild match arms\n", rel_target, fn_name, enum_name
        }
      }
    ' "${activation_file}" "${target_file}"
  )"

  if [ -n "${findings}" ]; then
    while IFS= read -r line; do
      [ -n "${line}" ] && record_error "${line}"
    done <<<"${findings}"
  fi
}

ACTIVATION_FILE="${REPO_ROOT}/pkg/temporal/activation.blood"
if [ -f "${ACTIVATION_FILE}" ]; then
  if [ -f "${REPO_ROOT}/pkg/temporal/runtime/engine_storage_outbound.blood" ]; then
    check_enum_rebuilder \
      "${ACTIVATION_FILE}" \
      "WorkflowCommand" \
      "${REPO_ROOT}/pkg/temporal/runtime/engine_storage_outbound.blood" \
      "store_completion_external_payloads" \
      "pkg/temporal/runtime/engine_storage_outbound.blood"
    check_enum_rebuilder \
      "${ACTIVATION_FILE}" \
      "WorkflowActivationCompletion" \
      "${REPO_ROOT}/pkg/temporal/runtime/engine_storage_outbound.blood" \
      "finalize_outbound_completion_with_storage" \
      "pkg/temporal/runtime/engine_storage_outbound.blood"
  fi
  if [ -f "${REPO_ROOT}/pkg/temporal/core_proto/completion_decode.blood" ]; then
    check_enum_rebuilder \
      "${ACTIVATION_FILE}" \
      "WorkflowCommand" \
      "${REPO_ROOT}/pkg/temporal/core_proto/completion_decode.blood" \
      "attach_command_user_metadata" \
      "pkg/temporal/core_proto/completion_decode.blood"
  fi
fi

# ----------------------------------------------------------------------------
# Layers 2 & 3: Single-pass sanitized loop & accept_nonblocking scanner
# ----------------------------------------------------------------------------

BLOOD_FILES=()
for root_dir in "${REPO_ROOT}/pkg" "${REPO_ROOT}/samples"; do
  if [ -d "${root_dir}" ]; then
    while IFS= read -r f; do
      BLOOD_FILES+=("${f}")
    done < <(find "${root_dir}" -type f -name '*.blood' | LC_ALL=C sort)
  fi
done

if [ "${#BLOOD_FILES[@]}" -gt 0 ]; then
  source_findings="$(
    awk -v repo_prefix="${REPO_ROOT}/" "
      ${AWK_SHARED_LIB}
    "'
      function scan_for_post_in_pos(text, start_idx,    n, pos, prev_dot, ch, close_idx, tok_start, tok, was_dot) {
        n = length(text); pos = start_idx; prev_dot = 0
        while (pos <= n) {
          while (pos <= n && substr(text, pos, 1) ~ /[ \t\r\n]/) pos++
          if (pos > n) return 0
          ch = substr(text, pos, 1)
          if (ch == ";" || ch == "}" || ch == ")" || ch == "]") return 0
          if (ch == "(" || ch == "[" || ch == "{") {
            close_idx = find_matching_delim(text, pos, ch, (ch == "(" ? ")" : (ch == "[" ? "]" : "}")))
            if (close_idx == 0) return 0
            pos = close_idx + 1; prev_dot = 0; continue
          }
          if ((ch == "r" && substr(text, pos + 1, 1) == "#" && substr(text, pos + 2, 1) ~ /[A-Za-z_]/) || ch ~ /[A-Za-z_]/) {
            tok_start = pos
            if (ch == "r" && substr(text, pos + 1, 1) == "#") pos += 2
            while (pos <= n && substr(text, pos, 1) ~ /[A-Za-z0-9_]/) pos++
            tok = substr(text, tok_start, pos - tok_start)
            was_dot = prev_dot; prev_dot = 0
            if (!was_dot && tok == "in") return pos
            continue
          }
          prev_dot = (ch == "." && substr(text, pos, 2) != "..")
          pos++
        }
        return 0
      }

      function find_loop_body_open_brace(text, kw, start_idx,    k, in_end) {
        if (kw == "loop") {
          k = skip_loop_expr(text, start_idx)
          if (k == 0) return 0
          # skip_loop_expr returns b_close + 1; locate the matching open `{` via scan:
          k = start_idx
          while (substr(text, k, 1) ~ /[ \t\r\n]/) k++
          if (substr(text, k, 1) == "(") {
            k = find_matching_delim(text, k, "(", ")") + 1
            while (substr(text, k, 1) ~ /[ \t\r\n]/) k++
          }
          return k
        }
        if (kw == "for") {
          in_end = scan_for_post_in_pos(text, start_idx)
          return (in_end > 0 ? parse_header_expr(text, in_end) : 0)
        }
        return parse_header_expr(text, start_idx)
      }

      function check_file_loops(rel, text, line_start, n_lines,    poll_re, spin_re, yield_re, n, pos, sub_txt, kw_pos, kw_tok, kw, kw_end, b_open, b_close, loop_count, loop_kw, loop_start, loop_hdr_start, loop_open, loop_close, idx, m, hdr_start, hdr_len, direct_hdr, body_start, body_len, direct_yield_body, direct_poll_body, cut_from, cut_to, is_poll, line_no) {
        poll_re = "\\.(nexus_completions|workflow_completions|activity_completions|activity_heartbeats|workflow_eviction_requests|recorded_rpc_calls)[ \t\r\n]*\\("
        spin_re = "(^|[^A-Za-z0-9_])spin(s)?[ \t\r\n]*(<=?|>=?|\\+=)"
        if (text !~ poll_re && text !~ spin_re) return
        yield_re = "(^|[^A-Za-z0-9_#])(sleep|yield|yield_now|recv|receive|recv_timeout|receive_timeout)[ \t\r\n]*\\("

        loop_count = 0; n = length(text); pos = 1
        while (pos <= n) {
          sub_txt = substr(text, pos)
          if (!match(sub_txt, /(while|loop|for)([^A-Za-z0-9_]|$)/)) break
          kw_pos = pos + RSTART - 1
          kw_tok = substr(sub_txt, RSTART, RLENGTH)
          match(kw_tok, /^(while|loop|for)/)
          kw = substr(kw_tok, RSTART, RLENGTH)
          kw_end = kw_pos + length(kw)
          if (kw_pos > 1 && substr(text, kw_pos - 1, 1) ~ /[A-Za-z0-9_.#]/) { pos = kw_end; continue }
          b_open = find_loop_body_open_brace(text, kw, kw_end)
          if (b_open == 0) { pos = kw_end; continue }
          b_close = find_matching_delim(text, b_open, "{", "}")
          if (b_close == 0) { pos = kw_end; continue }
          loop_count++
          loop_kw[loop_count] = kw; loop_start[loop_count] = kw_pos
          loop_hdr_start[loop_count] = kw_end; loop_open[loop_count] = b_open; loop_close[loop_count] = b_close
          pos = kw_end
        }

        for (idx = 1; idx <= loop_count; idx++) {
          kw = loop_kw[idx]
          hdr_start = loop_hdr_start[idx]; hdr_len = loop_open[idx] - hdr_start
          direct_hdr = (hdr_len > 0 ? substr(text, hdr_start, hdr_len) : "")
          body_start = loop_open[idx] + 1; body_len = loop_close[idx] - loop_open[idx] - 1
          direct_yield_body = (body_len > 0 ? substr(text, body_start, body_len) : "")
          direct_poll_body = direct_yield_body
          for (m = 1; m <= loop_count; m++) {
            if (m != idx && loop_start[m] >= hdr_start && loop_close[m] <= loop_open[idx] - 1) {
              cut_from = loop_start[m] - hdr_start + 1
              cut_to = loop_close[m] - hdr_start + 1
              if (loop_kw[m] == "for") cut_from = loop_open[m] - hdr_start + 1
              direct_hdr = blank_span(direct_hdr, cut_from, cut_to)
            }
            if (m != idx && loop_start[m] >= body_start && loop_close[m] <= loop_close[idx] - 1) {
              cut_from = loop_start[m] - body_start + 1
              cut_to = loop_close[m] - body_start + 1
              direct_yield_body = blank_span(direct_yield_body, cut_from, cut_to)
              if (loop_kw[m] == "for") cut_from = loop_open[m] - body_start + 1
              direct_poll_body = blank_span(direct_poll_body, cut_from, cut_to)
            }
          }
          is_poll = 0
          if (kw == "while" || kw == "loop") {
            if (direct_hdr ~ poll_re || direct_hdr ~ spin_re || direct_poll_body ~ poll_re || direct_poll_body ~ spin_re) is_poll = 1
          } else if (direct_poll_body ~ poll_re || direct_poll_body ~ spin_re) {
            is_poll = 1
          }
          if (is_poll && direct_yield_body !~ yield_re) {
            line_no = offset_to_line(loop_start[idx], line_start, n_lines)
            printf "%s:%d: unyielded busy-spin polling loop (use yielded std.tasks.sleep polling instead of tight spin)\n",
              rel, line_no
          }
        }
      }

      function has_set_nonblocking_false(text,    n, pos, sub_txt, hit, p_open, p_close, args, alen, i, ch, d, p, b, seg, argc, arg1, arg2) {
        n = length(text); pos = 1
        while (pos <= n) {
          sub_txt = substr(text, pos)
          if (!match(sub_txt, /(^|[^A-Za-z0-9_#])set_nonblocking[ \t\r\n]*\(/)) return 0
          hit = pos + RSTART - 1; p_open = hit + RLENGTH - 1
          p_close = find_matching_delim(text, p_open, "(", ")")
          if (p_close == 0) return 0
          args = substr(text, p_open + 1, p_close - p_open - 1)
          alen = length(args); d = 0; p = 0; b = 0; seg = ""; argc = 0; arg1 = ""; arg2 = ""
          for (i = 1; i <= alen; i++) {
            ch = substr(args, i, 1)
            if (ch == "{") { d++; seg = seg ch; continue }
            if (ch == "}") { if (d > 0) d--; seg = seg ch; continue }
            if (ch == "(") { p++; seg = seg ch; continue }
            if (ch == ")") { if (p > 0) p--; seg = seg ch; continue }
            if (ch == "[") { b++; seg = seg ch; continue }
            if (ch == "]") { if (b > 0) b--; seg = seg ch; continue }
            if (ch == "," && d == 0 && p == 0 && b == 0) {
              argc++
              if (argc == 1) arg1 = trim(seg); else if (argc == 2) arg2 = trim(seg)
              seg = ""
            } else {
              seg = seg ch
            }
          }
          seg = trim(seg)
          if (seg != "") {
            argc++
            if (argc == 1) arg1 = seg; else if (argc == 2) arg2 = seg
          }
          while (arg2 ~ /^\(.*\)$/ && find_matching_delim(arg2, 1, "(", ")") == length(arg2)) {
            arg2 = trim(substr(arg2, 2, length(arg2) - 2))
          }
          if (argc == 2 && arg1 != "" && arg2 == "false") return 1
          pos = p_open + 1
        }
        return 0
      }

      function check_file_accept_nonblocking(rel, text,    accept_re, would_block_re, trimmed, pos, bounds) {
        accept_re = "(^|[^A-Za-z0-9_#])([A-Za-z_][A-Za-z0-9_]*\\.)*Net\\.accept_nonblocking[ \t\r\n]*\\("
        if (text !~ accept_re) return
        trimmed = text; pos = 1
        while (find_fn_body_bounds(trimmed, "accept_nonblocking", pos, bounds)) {
          trimmed = blank_span(trimmed, bounds["open"], bounds["close"])
          pos = bounds["close"] + 1
        }
        if (trimmed !~ accept_re) return
        would_block_re = "\\.WouldBlock([^A-Za-z0-9_]|$)"
        if (trimmed !~ would_block_re && !has_set_nonblocking_false(trimmed)) {
          printf "%s: calls std.sys.Net.accept_nonblocking without .WouldBlock handling or set_nonblocking(conn, false) (use Net.accept + set_nonblocking(conn, false) to avoid WouldBlock flakes)\n",
            rel
        }
      }

      function finish_current_file(    text) {
        if (cur_lines <= 0) return
        text = join_lines_with_offsets(cur_buf, cur_lines, cur_offsets)
        check_file_loops(cur_rel, text, cur_offsets, cur_lines)
        check_file_accept_nonblocking(cur_rel, text)
      }

      BEGIN { cur_lines = 0; cur_rel = "" }
      FNR == 1 {
        if (cur_lines > 0) finish_current_file()
        lex_reset(); delete cur_buf; cur_lines = 0
        cur_rel = FILENAME
        if (index(cur_rel, repo_prefix) == 1) cur_rel = substr(cur_rel, length(repo_prefix) + 1)
      }
      { cur_lines++; cur_buf[cur_lines] = sanitize_line($0) }
      END { if (cur_lines > 0) finish_current_file() }
    ' "${BLOOD_FILES[@]}"
  )"
  if [ -n "${source_findings}" ]; then
    while IFS= read -r line; do
      [ -n "${line}" ] && record_error "${line}"
    done <<<"${source_findings}"
  fi
fi

if [ "${ERROR_COUNT}" -gt 0 ]; then
  exit 1
fi

printf 'check-repo-invariants: passed (files=%d)\n' "${#BLOOD_FILES[@]}"
