#!/usr/bin/env python3
"""Claude Code の PostToolUse hook。編集した Markdown の、目では見つけにくい崩れを知らせる。

1. 太字の内側の端に全角の約物がある。CommonMark では、約物に接した ** は
   外側に空白か約物が無いと太字の区切りにならず、** がそのまま表示される。
   崩れる: **前者（冒頭に立てる）**を ／ 安全: **前者**（冒頭に立てる）を
2. ハングルの混入。

見るのは編集で書き込んだ文字列（Write の content、Edit の new_string、MultiEdit の各 new_string）
だけ。元からある行は見ないので、引用したハングルなどを勝手に直させない。
見つけたら終了コード 2 と stderr で Claude に返し、直させる。
コードブロックとインラインコードの中は見ない。** が奇数個の行は glob などの
可能性があるので見ない。入力が読めないときやファイルが無いときは何もしない。
"""

import json
import re
import sys
import unicodedata

DELIM = re.compile(r"(?<![*\\])\*\*(?!\*)")
INLINE_CODE = re.compile(r"`+[^`]*`+")
FENCE = re.compile(r"^\s*(`{3,}|~{3,})")
HANGUL = re.compile(r"[\u1100-\u11ff\u3130-\u318f\uac00-\ud7af]")


def is_space(c):
    return c == "" or c.isspace()


def is_punct(c):
    return c != "" and unicodedata.category(c)[0] in "PS"


def opener_ok(prev, nxt):
    return not is_space(nxt) and (not is_punct(nxt) or is_space(prev) or is_punct(prev))


def closer_ok(prev, nxt):
    return not is_space(prev) and (not is_punct(prev) or is_space(nxt) or is_punct(nxt))


def check_line(line):
    problems = []
    if HANGUL.search(line):
        problems.append("ハングルが混ざっています")
    positions = [m.start() for m in DELIM.finditer(line)]
    if positions and len(positions) % 2 == 0:
        for i, pos in enumerate(positions):
            prev = line[pos - 1] if pos > 0 else ""
            nxt = line[pos + 2] if pos + 2 < len(line) else ""
            ok = opener_ok(prev, nxt) if i % 2 == 0 else closer_ok(prev, nxt)
            if not ok:
                problems.append("太字の ** が全角の約物と接していて、** がそのまま表示されます。約物を太字の外に出してください")
                break
    return problems


def edited_texts(tool_input, path):
    """編集で書き込んだ文字列を返す。元からある行の問題で、頼まれていない箇所を直させないため。"""
    if "content" in tool_input:
        return [tool_input["content"]]
    if "new_string" in tool_input:
        return [tool_input["new_string"]]
    if "edits" in tool_input:
        return [e.get("new_string", "") for e in tool_input["edits"]]
    with open(path, encoding="utf-8") as f:
        return [f.read()]


def check_text(text, label):
    findings = []
    fence = None  # 開いているフェンスの (文字, 長さ)
    for no, raw in enumerate(text.splitlines(), 1):
        m = FENCE.match(raw)
        if m:
            char, length = m.group(1)[0], len(m.group(1))
            if fence is None:
                fence = (char, length)
                continue
            # 開いたときと同じ文字で、同じ長さ以上のフェンスだけが閉じる
            if char == fence[0] and length >= fence[1] and not raw.strip()[length:].strip():
                fence = None
                continue
        if fence is not None:
            continue
        # インラインコードはバッククォート1文字に縮める。中の ** は見ず、
        # 隣の ** から見た約物（`）としての扱いは残す
        for problem in check_line(INLINE_CODE.sub("`", raw)):
            findings.append(f"{label}:{no}: {problem}: {raw.strip()}")
    return findings


def main():
    try:
        tool_input = json.load(sys.stdin)["tool_input"]
        path = tool_input["file_path"]
    except Exception:
        return 0
    if not path.endswith((".md", ".markdown")):
        return 0
    try:
        texts = edited_texts(tool_input, path)
    except (OSError, UnicodeDecodeError):
        return 0

    findings = []
    for i, text in enumerate(texts):
        label = path if len(texts) == 1 else f"{path}（{i + 1}件目の編集）"
        findings += check_text(text, label)

    if not findings:
        return 0
    print("Markdown の崩れを見つけました。直してください。", file=sys.stderr)
    print("\n".join(findings), file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
