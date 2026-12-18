#!/usr/bin/env bash
# Claude Code の PostToolUse フック md-guard.py の判定を検証する。
# 実行: bash tests/md-guard.test.sh
#
# Markdown のインラインコードを含む本文はそのまま渡す必要がある
# shellcheck disable=SC2016

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
GUARD="${REPO_ROOT}/dot_claude/hooks/executable_md-guard.py"

PASS=0
FAIL=0
WORK=$(mktemp -d "${TMPDIR:-/tmp}/md-guard.XXXXXX")
trap 'rm -rf "${WORK}"' EXIT

# $1=期待(pass|block) $2=ラベル $3=ファイル名 $4=ファイルの中身
assert_md() {
  local expected="$1" label="$2" name="$3" body="$4"
  local path="${WORK}/${name}" got
  printf '%s\n' "${body}" >"${path}"
  printf '{"tool_name":"Edit","tool_input":{"file_path":"%s"}}' "${path}" |
    python3 "${GUARD}" >/dev/null 2>&1
  case $? in
  0) got=pass ;;
  2) got=block ;;
  *) got=error ;;
  esac
  if [[ "${got}" == "${expected}" ]]; then
    echo "  ok: ${label} (${got})"
    PASS=$((PASS + 1))
  else
    echo "  FAIL: ${label} (expected=${expected} actual=${got})"
    FAIL=$((FAIL + 1))
  fi
}

[[ -f "${GUARD}" ]] || {
  echo "guard not found: ${GUARD}"
  exit 2
}

echo "case 1:太字の内側の端に全角の約物があると崩れる"
assert_md block "閉じの直前に全角括弧" a.md '**前者（冒頭に立てる）**を選ぶ'
assert_md block "開きの直後に鉤括弧" b.md 'これは**「引用」**です'
assert_md block "閉じの直前に句点" c.md '**ここで終わる。**次の文'

echo "case 2: 約物を太字の外に出せば崩れない"
assert_md pass "約物の手前で閉じる" d.md '**前者**（冒頭に立てる）を選ぶ'
assert_md pass "鉤括弧の内側で太字にする" e.md 'これは「**引用**」です'
assert_md pass "約物が無い太字" f.md 'これは**重要**です'
assert_md pass "英語の太字" g.md 'This is **bold**, really.'
assert_md pass "行頭の太字と空白" h.md '- **見出し（補足）** の説明'
assert_md pass "句点の直後から始まる太字" i.md '前の文。**次の文**です'

echo "case 3: コードの中は見ない"
assert_md pass "コードブロックの中" j.md $'```\n**前者（冒頭）**を\n```'
assert_md pass "インラインコードの中" k.md '書き方は `**前者（冒頭）**を` のようにしない'
assert_md pass "太字の端がインラインコード" k2.md '- **`notion-fetch` を使う。** 次の文'
assert_md pass "約物の後に太字とインラインコード" k3.md '本体。**`[^https://x]` の脚注を除く**'
assert_md block "インラインコードの後で崩れる" k4.md '**`x` を送らない。**理由'
assert_md pass "** が奇数個の行（glob）" l.md 'パターンは **/*.md を使う'

echo "case 4: ハングルの混入"
assert_md block "ハングルを含む行" m.md '日本語の文に 한국어 が混ざる'
assert_md pass "コードブロックの中のハングル" n.md $'```\n한국어\n```'

echo "case 5: 長いフェンスの中の短いフェンスで閉じない"
assert_md pass "4連バッククォートの中に3連" p.md $'````\n```\n**前者（冒頭）**を\n```\n````'
assert_md pass "チルダのフェンスの中にバッククォートのフェンス" q.md $'~~~\n```\n한국어\n~~~'

echo "case 6: 編集した部分だけを見る"
EDIT_PATH="${WORK}/r.md"
printf '%s\n' '引用: 한국어 の名前' '新しい行' >"${EDIT_PATH}"
if jq -cn --arg p "${EDIT_PATH}" '{tool_name:"Edit",tool_input:{file_path:$p,old_string:"x",new_string:"新しい行"}}' |
  python3 "${GUARD}" >/dev/null 2>&1; then
  echo "  ok: 編集していない行の問題は見ない"
  PASS=$((PASS + 1))
else
  echo "  FAIL: 編集していない行の問題は見ない"
  FAIL=$((FAIL + 1))
fi
if ! jq -cn --arg p "${EDIT_PATH}" '{tool_name:"MultiEdit",tool_input:{file_path:$p,edits:[{old_string:"a",new_string:"ok"},{old_string:"b",new_string:"**だめ。**です"}]}}' |
  python3 "${GUARD}" >/dev/null 2>&1; then
  echo "  ok: MultiEdit の各編集を見る"
  PASS=$((PASS + 1))
else
  echo "  FAIL: MultiEdit の各編集を見る"
  FAIL=$((FAIL + 1))
fi

echo "case 7: 対象外"
assert_md pass "Markdown 以外のファイル" o.txt '**前者（冒頭に立てる）**を選ぶ'
if printf '{"tool_name":"Edit","tool_input":{"file_path":"%s"}}' "${WORK}/missing.md" |
  python3 "${GUARD}" >/dev/null 2>&1; then
  echo "  ok: 存在しないファイルは素通り"
  PASS=$((PASS + 1))
else
  echo "  FAIL: 存在しないファイルは素通り"
  FAIL=$((FAIL + 1))
fi
if printf 'not json' | python3 "${GUARD}" >/dev/null 2>&1; then
  echo "  ok: 解析できない入力は素通り"
  PASS=$((PASS + 1))
else
  echo "  FAIL: 解析できない入力は素通り"
  FAIL=$((FAIL + 1))
fi

echo
echo "pass=${PASS} fail=${FAIL}"
[[ "${FAIL}" -eq 0 ]]
