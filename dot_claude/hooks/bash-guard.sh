#!/usr/bin/env bash
# PreToolUse gate for the Bash tool.
#
# Why a script instead of an inline one-liner: the checks below must look for a
# flag anywhere in the command, not only right after `git`. Prefix patterns in
# permissions.deny cannot do that (`git push origin master --force` matches no
# `Bash(git push --force *)` rule), so the real gate lives here.
#
#   deny — irreversible history/worktree destruction
#   ask  — sandbox escapes, credential reads, write-mode API calls
#
# Fails closed: if the payload cannot be parsed, ask.

set -uo pipefail

emit() { # $1=decision $2=reason
  if command -v jq >/dev/null 2>&1; then
    jq -cn --arg d "$1" --arg r "$2" \
      '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:$d,permissionDecisionReason:$r}}'
  else
    printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"%s","permissionDecisionReason":"%s"}}' "$1" "$2"
  fi
  exit 0
}

command -v jq >/dev/null 2>&1 || emit ask "jq が見つからず Bash ガードを評価できません"

input=$(cat)
cmd=$(printf '%s' "$input" | jq -r '.tool_input.command // empty') ||
  emit ask "フック入力の解析に失敗しました"
escape=$(printf '%s' "$input" | jq -r '.tool_input.dangerouslyDisableSandbox // false')
desc=$(printf '%s' "$input" | jq -r '.tool_input.description // ""')

# ヒアドキュメントの本文は実行されるコマンドではないので検査対象から外す。
# 含めたままにすると、コミットメッセージやドキュメントに書いた
# "git push --force" のような文字列で誤検知する。終端行までを落とし、
# `<<EOF` を含む行そのものは残す。
if command -v perl >/dev/null 2>&1; then
  stripped=$(printf '%s' "$cmd" |
    perl -0777 -pe 's/(<<-?\s*(["\x27]?)(\w+)\2)(.*?)^[ \t]*\3[ \t]*$/$1/msg' 2>/dev/null)
  [ -n "$stripped" ] && cmd=$stripped
  # 引用符で囲んだコミットメッセージも実行されないので外す。「git restore の扱いを書く」
  # のようなメッセージを、restore の呼び出しと誤認しない。
  # 外すのは、中に $・バッククォート・もう一方の引用符・区切り（; | & 改行）が無いものだけ。
  # $ とバッククォートは入れ子の引用符の中でも展開・実行され、引用符や区切りがあると
  # シェルの実際の区切りと食い違って、別の呼び出しまでメッセージとみなしうる。
  # 外さなかったメッセージは中身ごと検査される（誤検知に倒れるが、すり抜けない）
  stripped=$(printf '%s' "$cmd" |
    perl -0777 -pe 's/(\s(?:-m|--message))(=|\s+)("[^"\\\$\x60\x27;|&\n]*"|\x27[^\x27"\$\x60;|&\n]*\x27)/$1$2MSG/g' 2>/dev/null)
  [ -n "$stripped" ] && cmd=$stripped
fi

# grep -q は一致した時点で終わるので、パイプで渡すと前段が SIGPIPE で落ち、pipefail で
# 偽になりうる。ヒアストリングで渡す
has() { grep -Eq "$1" <<<"$cmd"; }

# サブコマンドが実際に git/gh の呼び出しになっているか。`git -C path push` や
# `$(gh auth token)` のような形も拾い、文字列として言及しただけの場合は拾わない。
git_sub() { has "(^|[^[:alnum:]_-])git([[:space:]]+(-C|-c)[[:space:]]+[^[:space:]]+)*[[:space:]]+$1([^[:alnum:]_-]|$)"; }
gh_sub() { has "(^|[^[:alnum:]_-])gh[[:space:]]+$1([^[:alnum:]_-]|$)"; }

# 指定した git サブコマンドの「引数部分だけ」を取り出す。区切り（; | & 改行）で
# 切るので、`git push origin main && grep -f x` の `-f` を force と誤認しない。
# perl が無い環境ではコマンド全体を返す（過剰に deny 側へ倒す）。
PERL_OK=false
command -v perl >/dev/null 2>&1 && PERL_OK=true
git_args() {
  if [ "$PERL_OK" = true ]; then
    printf '%s' "$cmd" | SUB="$1" perl -0777 -ne '
      my $s = quotemeta($ENV{SUB});
      while (/(?:^|[^\w-])git(?:\s+-[cC]\s+\S+)*\s+$s(?![\w-])([^\n;|&]*)/g) { print "$1\n" }'
  else
    printf '%s' "$cmd"
  fi
}
in_args() { grep -Eq "$2" <<<"$(git_args "$1")"; }

# ---- deny: 取り返しがつかない操作。オプションの位置に依存しない ----
# --force-with-lease は末尾が続くのでこの条件には当たらない
if in_args push '(^|[[:space:]])(--force|-f)([[:space:]]|$)'; then
  emit deny "force push は禁止です。--force-with-lease を使うか、人手で実行してください"
fi
if in_args reset '(^|[[:space:]])--hard([[:space:]]|$)'; then
  emit deny "git reset --hard は作業ツリーを破壊するため禁止です"
fi
if in_args clean '(^|[[:space:]])(--force|-[a-zA-Z]*f[a-zA-Z]*)([[:space:]]|$)'; then
  emit deny "git clean -f は未追跡ファイルを消すため禁止です"
fi
# 未コミットの変更を捨てる操作。ブランチの切り替えだけなら通す。
# git_args は呼び出しごとに1行返すので、行ごとに判定する
FORCE_SHORT='-[a-zA-Z]*f[a-zA-Z]*'
checkout_discards() { # $1=checkout の引数1回分
  local a positional=0 skip=false
  grep -Eq "(^|[[:space:]])(--|\.|--force|${FORCE_SHORT})([[:space:]]|$)" <<<"$1" && return 0
  # パスを指定すると -- なしでもファイルの変更を捨てる。ref とパスの2つ以上の位置引数で判断する
  # （パス1つだけの `git checkout file` は ref と区別できず、ここでは拾えない）
  for a in $1; do
    if [ "$skip" = true ]; then skip=false; continue; fi
    case "$a" in
    # 値を取るオプションと、行き先が次の語に来るリダイレクト（> /dev/null）
    -b | -B | --orphan | \> | \>\> | \< | [0-9]\> | [0-9]\>\> | \&\>) skip=true ;;
    # オプションと、語の先頭から始まるリダイレクト（2>&1、>/dev/null）は数えない。
    # a.go>out のように途中に > がある語はパスとして数える
    -* | [\<\>]* | [0-9][\<\>]* | \&*) ;;
    *) positional=$((positional + 1)) ;;
    esac
  done
  [ "$positional" -ge 2 ]
}
restore_discards() { # $1=restore の引数1回分。--staged のみならステージを外すだけ
  grep -Eq '(^|[[:space:]])(--worktree|-[a-zA-Z]*W[a-zA-Z]*)([[:space:]]|$)' <<<"$1" && return 0
  ! grep -Eq '(^|[[:space:]])(--staged|-[a-zA-Z]*S[a-zA-Z]*)([[:space:]]|$)' <<<"$1"
}
while IFS= read -r args; do
  checkout_discards "$args" &&
    emit deny "git checkout で未コミットの変更を捨てる操作は禁止です。必要なら人手で実行してください"
done < <(git_sub checkout && git_args checkout)
in_args switch "(^|[[:space:]])(--force|--discard-changes|${FORCE_SHORT})([[:space:]]|$)" &&
  emit deny "git switch で未コミットの変更を捨てる操作は禁止です。必要なら人手で実行してください"
while IFS= read -r args; do
  restore_discards "$args" &&
    emit deny "git restore で作業ツリーの変更を捨てる操作は禁止です。ステージを外すだけなら --staged を使ってください"
done < <(git_sub restore && git_args restore)
if in_args stash '^[[:space:]]*(drop|clear)([^[:alnum:]_-]|$)'; then
  emit deny "git stash drop/clear は退避した変更を消すため禁止です"
fi
if git_sub filter-repo || git_sub filter-branch; then
  emit deny "履歴の書き換えは禁止です"
fi
gh_sub 'repo[[:space:]]+delete' && emit deny "リポジトリの削除は禁止です"

# ---- deny: プロジェクト配下の git/gh に escape は要らない ----
# excludedCommands は呼び出し全体が git/gh のときだけ効き、cd・-C・パイプが混ざると
# サンドボックス内に残って認証や署名で落ちる。プロジェクト配下なら呼び出しを分ければ
# 外に出られるので、承認を求める前に分けさせる。プロジェクト外のリポジトリは
# cd が次の呼び出しに引き継がれず、分けても外に出られないので対象外。
project=${CLAUDE_PROJECT_DIR:-$(printf '%s' "$input" | jq -r '.cwd // empty')}
outside_project() { # cd / git -C の行き先にプロジェクト外か解決できないパスがあるか
  local dir
  while IFS= read -r dir; do
    dir=${dir#[\"\']}
    dir=${dir%[\"\']}
    dir=${dir/#\~/$HOME}
    dir=${dir//\$HOME/$HOME}
    # 変数が残る行き先は解決できない。$TMPDIR の worktree などで分けても外に出られず
    # deny が繰り返されるので、外とみなして判定を人に委ねる
    [[ "$dir" == *\$* ]] && return 0
    # .. を含む相対パスと cd - も、プロジェクトの外へ出うるので同じ扱いにする
    [[ "$dir" == - || "$dir" == .. || "$dir" == ../* || "$dir" == */.. || "$dir" == */../* ]] && return 0
    [[ "$dir" == /* && "$dir" != "$project" && "$dir" != "$project"/* ]] && return 0
  done < <(printf '%s' "$cmd" |
    grep -Eo '(^|[^[:alnum:]_-])(cd|git[[:space:]]+-C)[[:space:]]+[^[:space:];&|]+' | awk '{print $NF}')
  return 1
}
if [ "$escape" = "true" ] && [ -n "$project" ] && { git_sub '[a-z-]+' || gh_sub '[a-z-]+'; } &&
  ! outside_project; then
  if has '(^|[^[:alnum:]_-])(cd|git[[:space:]]+-C)[[:space:]]' ||
    has '\|[[:space:]]*(head|tail|grep|wc|sort|uniq|sed|awk|jq|cut|less|cat)([[:space:]]|$)'; then
    emit deny "git/gh は呼び出し全体が git/gh だけならサンドボックス外で走るので escape は不要です。cd は単独の呼び出しで先に実行し（次の呼び出しに引き継がれる）、git -C は使わず、出力の絞り込みは -n・--oneline・--jq など git/gh 自身のオプションで行い、escape を外して再実行してください"
  fi
fi

# ---- deny: 承認を求める前に説明を書かせる ----
# 承認プロンプトに出るのは description だけで、ヒアドキュメントで渡す長い
# スクリプトはユーザが読んで判断できる形になっていない。説明が薄いまま承認を
# 求めるのを止める。ask ではなく deny なのは、deny の理由だけがモデルに返り、
# 説明を書き直して再提示させられるため。ユーザに丸投げしない。
#
# サンドボックス内で完結するコマンドは auto mode の審査で通り、人への承認は出ないので、
# ここは実際に人の承認を要する経路（escape と docker の変更系）だけを対象にする。
needs_detail=false
[ "$escape" = "true" ] && needs_detail=true
has '(^|[^[:alnum:]_-])docker[[:space:]]+(exec|run|cp|rm|rmi|build|buildx|volume|network|push|kill|stop)([^[:alnum:]_-]|$)' &&
  needs_detail=true
has '(^|[^[:alnum:]_-])docker[[:space:]]+compose[[:space:]]+([a-z-]+[[:space:]]+)*(up|down|exec|run|restart|rm|kill|stop)([^[:alnum:]_-]|$)' &&
  needs_detail=true

# 80 バイト＝日本語で約 27 文字。目的・副作用・可逆性を書けばまず超える。
if [ "$needs_detail" = true ] && [ "${#desc}" -lt 80 ]; then
  emit deny "承認が必要なコマンドですが description が短すぎて可否を判断できません（${#desc} バイト）。日本語で「目的／副作用（書き込むパス・触る DB とテーブル・接続先ホスト・削除や上書きの有無）／元に戻せるか／サンドボックス外で実行する理由」を書いた description を付けて再提示してください。ヒアドキュメントの中身も description 側で説明してください"
fi

# ---- ask: サンドボックス外実行 ----
# 認証情報を読み込むものは日常の承認に埋もれやすいので、理由文の先頭で知らせる
warn=""
has "direnv([[:space:]]|$)|\.envrc|(^|[/[:space:]\"'])\.env([._][[:alnum:]_.-]*)?([[:space:]\"';|&)]|$)|\.ssh(/|[[:space:]]|$)|\.aws/|\.config/(gh|gcloud)|\.kube/|\.netrc|gh[[:space:]]+auth[[:space:]]+token|security[[:space:]]+find-(generic|internet)-password|(^|[[:space:]])op[[:space:]]+(read|item|inject)" &&
  warn="⚠ 認証情報を読み込みます。"
[ "$escape" = "true" ] &&
  emit ask "${warn}サンドボックス外実行には承認が必要です（説明: ${desc}）。ループバック接続とローカル listen は allowLocalBinding で許可済みなので、それが理由なら escape は不要です"

# ---- ask: 認証情報・書き込み系 API ----
gh_sub 'auth[[:space:]]+token' && emit ask "認証トークンの取り出しには承認が必要です"
gh_sub '(secret|variable)[[:space:]]+(set|delete)' &&
  emit ask "リポジトリのシークレット/変数の変更には承認が必要です"
if gh_sub api && has '(-X|--method)[[:space:]=]+(POST|PUT|PATCH|DELETE)'; then
  emit ask "gh api による書き込み操作には承認が必要です"
fi

# ---- ask: git の実行経路を差し替える指定 ----
has '(^|[[:space:]])(--upload-pack|--receive-pack|--exec-path)(=|[[:space:]]|$)' &&
  emit ask "git の実行経路を差し替えるオプションです"
has '(^|[[:space:]])(GIT_SSH_COMMAND=|GIT_CONFIG_[A-Za-z_]*=)' &&
  emit ask "git の実行経路を差し替える環境変数です"
# `git -c` は任意コマンドを仕込めるので ask。`git -C` は作業ディレクトリを変えるだけなので通す。
has '(^|[^[:alnum:]_-])git[[:space:]]+-c([[:space:]]|=)' &&
  emit ask "git -c は設定を上書きして任意コマンドを実行できます"

exit 0
