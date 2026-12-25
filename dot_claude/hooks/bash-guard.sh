#!/usr/bin/env bash
# PreToolUse gate for the Bash tool.
#
# Why a script instead of an inline one-liner: the checks below must look for a
# flag anywhere in the command, not only right after `git`. Prefix patterns in
# permissions.deny cannot do that (`git push origin master --force` matches no
# `Bash(git push --force *)` rule), so the real gate lives here.
#
#   deny — irreversible history/worktree destruction
#   ask  — risky sandbox escapes,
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
  # 引用符で囲んだコミットメッセージは外さない。正規表現では引用符の入れ子や
  # エスケープをシェルと同じには読めず、外すとすり抜けの穴になるため。
  # メッセージで git restore などに触れると deny されるので、言い換えるか -F で渡す
fi

# grep -q は一致した時点で終わるので、パイプで渡すと前段が SIGPIPE で落ち、pipefail で
# 偽になりうる。ヒアストリングで渡す
has() { grep -Eq "$1" <<<"$cmd"; }

# サブコマンドが実際に git/gh の呼び出しになっているか。`git -C path push` や
# `$(gh auth token)` のような形も拾い、文字列として言及しただけの場合は拾わない。
# git とサブコマンドの間には、-C <path> や --git-dir=<path>、--no-pager などが入りうる
WORD="([^[:space:]\"']|\"[^\"]*\"|'[^']*')+"
GIT_OPTS="([[:space:]]+(-[Cc]|--(git-dir|work-tree|namespace))[[:space:]]+${WORD}|[[:space:]]+-${WORD})*"
git_sub() { has "(^|[^[:alnum:]_-])git${GIT_OPTS}[[:space:]]+$1([^[:alnum:]_-]|$)"; }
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
      my $w = qr/(?:[^\s"\x27]|"[^"]*"|\x27[^\x27]*\x27)+/;
      my $o = qr/(?:\s+(?:-[cC]|--(?:git-dir|work-tree|namespace))\s+$w|\s+-$w)*/;
      while (/(?:^|[^\w-])git$o\s+$s(?![\w-])([^\n;|&]*)/g) { print "$1\n" }'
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

# ---- pass: herdr の見るだけの操作 ----
# 通信口がサンドボックスの外にあり escape が必須だが、画面や一覧を読むだけで何も変えない。
# 知っている引数だけの単独の呼び出しに限り、連結・置換・別マシン（machine/t7）は通さない
T='( [A-Za-z0-9_][A-Za-z0-9_-]*)?'
HERDR_READ="^(hc read$T( --lines [0-9]+| --json)*|hc get$T( --json)*|hc ls( --all| --json| --table)*"
HERDR_READ+="|hc wait$T( --children (any|all)| --timeout [0-9]+| --json)*|herdr-app ls)\$"
[[ "$cmd" =~ $HERDR_READ ]] && exit 0

# ---- 人に聞く escape の見分け ----
# escape をすべて人に聞くと1日140件ほどになり、危ないものが埋もれる。ここに当たるものだけ
# 人に聞き、残りは auto mode の自動審査に任せる。文字列で見分けるので、ファイルに書いた
# スクリプトの中身や変数に入れたコマンド名は拾えない。迷う形は人に聞く側へ倒す
risk=""
# 呼び出しのたびに走るので、grep を起動せず bash の中で照合する
risky() { [[ "${3-$flat}" =~ $2 ]] && risk="${risk:+${risk}・}$1"; }
# `git -c` は任意コマンドを仕込めるので聞く。`git -C` は作業ディレクトリを変えるだけなので通す
GIT_EXEC="(^|[[:space:]])(--upload-pack|--receive-pack|--exec-path)(=|[[:space:]]|$)|(^|[[:space:]])(GIT_SSH_COMMAND=|GIT_CONFIG_[A-Za-z_]*=)|(^|[^[:alnum:]_-])git${GIT_OPTS}[[:space:]]+-c([[:space:]]|=)"
B='(^|[^[:alnum:]_-])'
E='([^[:alnum:]_-]|$)'
CRED="direnv([[:space:]]|$)|\.envrc|(^|[=:/<(@[:space:]\"'])\.env([._][[:alnum:]_.-]*)?([[:space:]\"';|&)<>*:,]|$)"
CRED+="|\.(ssh|aws|kube|azure|gnupg|npmrc|netrc)([^[:alnum:]_-]|$)|\.config/(gh|gcloud)|\.docker/config"
CRED+="|[[:alnum:]_*-]\.(pem|key)([^[:alnum:]_-]|$)|credentials\.(json|ya?ml|db)|(^|[=:/[:space:]\"'])secrets/"
CRED+="|gh[[:space:]]+auth[[:space:]]+token|security[[:space:]]+find-(generic|internet)-password|(^|[[:space:]])op[[:space:]]+(read|item|inject)"
CRED+="|gcloud[^;|&]*[[:space:]](print-(access|identity)-token|secrets)|kubectl[^;|&]*[[:space:]]secrets?([^[:alnum:]_-]|$)|secretsmanager|get-parameter|get-session-token|assume-role|get-login-password"
if [ "$escape" = "true" ]; then
  # 行末の \ による継続だけをつなぎ、ほかの改行は区切りとして扱う。
  # macOS 標準の bash 3.2 は長い文字列の ${x//a/b} が極端に遅いので awk に任せる
  flat=$(awk 'NR > 1 { printf "%s", sep } { sep = sub(/\\$/, "") ? " " : ";"; printf "%s", $0 }' <<<"$cmd")
  shopt -s nocasematch
  risky "認証情報" "$CRED"
  risky "削除" "${B}(rm|rmdir|unlink|shred|truncate|trash)${E}|[[:space:]]--?delete${E}|${B}git[^;|&]*[[:space:]](worktree[[:space:]]+remove|(branch|tag)[[:space:]]([^;|&]*[[:space:]])?-[a-z]*d([[:space:]]|$))"
  # クラウドの CLI は動詞が多く書き込みを数え上げられないので、読み取りを取り除いて残れば聞く
  CLOUD='(aws|gcloud|gsutil|bq|kubectl|helm|terraform|tofu)'
  READS='(ls|list|describe|get|batch-get|head|tail|filter|lookup|search|logs|read|show|diff|top|explain|status|version|plan|validate|fmt|output|test|init|template|lint|stat|cat|wait|start-query)'
  cloud_rest=""
  [[ "$flat" =~ ${B}${CLOUD}[[:space:]] ]] &&
    cloud_rest=$(sed -E "s/${CLOUD}([[:space:]][^;|&]*)?[[:space:]]${READS}(-[a-z-]+)?([[:space:];|&)]|$)/ /g" <<<"$flat")
  # -n test のように引数が読み取りの語と重なることがあるので、書き込みの動詞があれば先に聞く側へ倒す
  WRITES='(apply|create|delete|destroy|patch|replace|edit|set|scale|rollout|drain|cordon|taint|label|annotate|exec|run|install|uninstall|upgrade|rollback|import|deploy|update|put|cp|mv|rm|rb|mb|sync)'
  [[ -n "$cloud_rest" && "$flat" =~ ${B}${CLOUD}[[:space:]]([^\;\|\&]*[[:space:]])?${WRITES}(-[a-z-]+)?([[:space:]\;\|\&\)]|$) ]] && cloud_rest=$flat
  risky "インフラの変更" "${B}${CLOUD}[[:space:]]+[^;|&[:space:]]" "$cloud_rest"
  risky "パッケージの公開" "${B}(npm|pnpm|yarn|cargo|gem|twine)[[:space:]]([^;|&]*[[:space:]])?(publish|upload|push)${E}"
  risky "データベースの変更" "${B}(psql|mysql|mariadb|sqlite3)[[:space:]].*(^|[^[:alnum:]_])(update|insert|alter|grant|revoke|create|merge|delete|drop|truncate|replace)[[:space:]]"
  # shellcheck disable=SC2001 # 上の awk と同じ理由で ${x//a/b} を避ける
  risky "本番" "(^|[^a-z])(prod|production)([^a-z]|$)" "$(sed 's/NODE_ENV=production//g' <<<"$flat")"
  risky "docker の変更" "${B}docker(-compose)?[[:space:]]([^;|&]*[[:space:]])?(exec|run|create|cp|rm|rmi|build|buildx|push|kill|stop|start|up|down|restart|volume|network|system|prune)${E}"
  risky "herdr の操作" "${B}(hc|herdr|herdr-app)${E}"
  # gh は読み取りの呼び出しを取り除き、それでも残れば書き込みとみなす
  gh_rest=$flat
  [[ "$flat" == *gh* ]] && gh_rest=$(sed -E 's/gh[[:space:]]+(pr|issue|run|repo|release)[[:space:]]+(view|list|diff|checks|status|watch)//g' <<<"$flat")
  risky "push・GitHub への書き込み" "${B}git${GIT_OPTS}[[:space:]]+push${E}|${B}gh[[:space:]]" "$gh_rest"
  risky "外部との通信" "${B}(curl|wget|ssh|scp|sftp|rsync|nc|ncat|telnet)${E}"
  # オプションは値を取ることがある（bash -euo pipefail -c）。パイプの先はパスや env の前置きも見る
  # python3 -m <モジュール> から後ろは、モジュールへの引数なので見ない
  SHPY='(bash|sh|zsh|python[0-9.]*)'
  EVAL='(node|deno|bun|ruby|perl|php|osascript)'
  opts="[\"']?([[:space:]]+-[^m[:space:]][^[:space:]]*([[:space:]]+[^-[:space:]][^[:space:]]*)?)*"
  risky "スクリプトの直接実行" "<<|${B}eval${E}|${B}${SHPY}${opts}[[:space:]]+(-[a-z0-9]*c([^a-z]|$)|-c[^[:space:]])|${B}${EVAL}${opts}[[:space:]]+(-[a-z0-9]*[epr]([^a-z]|$)|--(eval|print))|${B}(${SHPY}|${EVAL})${opts}[[:space:]]*(<|[[:space:]]-([[:space:]]|$))|(^|[^|])\|&?[[:space:]]*((env|xargs|nohup|time|command|exec)[[:space:]]([^;|&]*[[:space:]])?)?([^[:space:];|&]*/)?(${SHPY}|${EVAL})([[:space:]]+-[^m[:space:]][^[:space:]]*)*([[:space:]]+-s[[:space:]]|[[:space:]]*([0-9]?[<>]|[;&|)\"']|$))"
  risky "許可の設定の変更" "[._]claude/?([^/[:alnum:]_-]|$)|[._]claude/(settings|hooks)|${B}chezmoi[^;|&]*[[:space:]](apply|update|init|forget)${E}"
  risky "git の設定の変更" "${B}git${GIT_OPTS}[[:space:]]+config[[:space:]]([^;|&]*[[:space:]])?(core\.(hookspath|pager|sshcommand|fsmonitor|editor|askpass|gitproxy)|(alias|filter|diff|merge|credential|include|includeif|pager|sequence|gpg|url)\.[^[:space:]]+)[[:space:]]+[^;|&<>[:space:]]"
  shopt -u nocasematch
  # -C と -c を区別するので、大文字と小文字を分ける設定に戻してから見る
  risky "git の実行経路の差し替え" "$GIT_EXEC|(^|[[:space:];&|(])GIT_(SSH|PAGER|EDITOR|SEQUENCE_EDITOR|EXTERNAL_DIFF|EXEC_PATH|ASKPASS|PROXY_COMMAND)=" \
    "$(sed -E 's/GIT_(PAGER=cat|EDITOR=true)([[:space:]]|$)/ /g' <<<"$flat")"
fi

# ---- deny: 承認を求める前に説明を書かせる ----
# 承認プロンプトに出るのは description だけで、ヒアドキュメントで渡す長い
# スクリプトはユーザが読んで判断できる形になっていない。説明が薄いまま承認を
# 求めるのを止める。ask ではなく deny なのは、deny の理由だけがモデルに返り、
# 説明を書き直して再提示させられるため。ユーザに丸投げしない。
#
# サンドボックス内で完結するコマンドは auto mode の審査で通り、人への承認は出ないので、
# ここは実際に人の承認を要する経路（人に聞く escape と docker の変更系）だけを対象にする。
needs_detail=false
[ -n "$risk" ] && needs_detail=true
has '(^|[^[:alnum:]_-])docker[[:space:]]+(exec|run|cp|rm|rmi|build|buildx|volume|network|push|kill|stop)([^[:alnum:]_-]|$)' &&
  needs_detail=true
has '(^|[^[:alnum:]_-])docker[[:space:]]+compose[[:space:]]+([a-z-]+[[:space:]]+)*(up|down|exec|run|restart|rm|kill|stop)([^[:alnum:]_-]|$)' &&
  needs_detail=true

# 80 バイト＝日本語で約 27 文字。目的・副作用・可逆性を書けばまず超える。
if [ "$needs_detail" = true ] && [ "${#desc}" -lt 80 ]; then
  emit deny "承認が必要なコマンドですが description が短すぎて可否を判断できません（${#desc} バイト）。日本語で「目的／副作用（書き込むパス・触る DB とテーブル・接続先ホスト・削除や上書きの有無）／元に戻せるか／サンドボックス外で実行する理由」を書いた description を付けて再提示してください。ヒアドキュメントの中身も description 側で説明してください"
fi

# ---- ask: 危ないサンドボックス外実行 ----
# 認証情報を読み込むものは日常の承認に埋もれやすいので、理由文の先頭で知らせる
warn=""
[[ "$risk" == 認証情報* ]] && warn="⚠ 認証情報を読み込みます。"
[ -n "$risk" ] &&
  emit ask "${warn}サンドボックス外実行の承認が必要です（該当: ${risk}／説明: ${desc}）"

# ---- ask: 認証情報・書き込み系 API ----
gh_sub 'auth[[:space:]]+token' && emit ask "認証トークンの取り出しには承認が必要です"
gh_sub '(secret|variable)[[:space:]]+(set|delete)' &&
  emit ask "リポジトリのシークレット/変数の変更には承認が必要です"
if gh_sub api && has '(-X|--method)[[:space:]=]+(POST|PUT|PATCH|DELETE)'; then
  emit ask "gh api による書き込み操作には承認が必要です"
fi

# ---- ask: git の実行経路を差し替える指定 ----
has "$GIT_EXEC" && emit ask "git の実行経路や設定を差し替える指定です。任意のコマンドを実行できます"

exit 0
