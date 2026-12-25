#!/usr/bin/env bash
# Claude Code の PreToolUse フック bash-guard.sh の判定を検証する。
# 実行: bash tests/bash-guard.test.sh
#
# 判定対象のコマンド文字列は展開せずそのままフックへ渡す必要がある
# shellcheck disable=SC2016

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
GUARD="${REPO_ROOT}/dot_claude/hooks/bash-guard.sh"

# 承認を要する経路で deny を回避できる長さの説明。目的・副作用・可逆性を書けば
# 自然に超える量で、閾値ちょうどの検査は case 8 で別に行う。
DESC_OK="統合テストを実行する。localhost:5432 の Postgres に接続し public スキーマを truncate して seed を入れ直す。使い捨て DB なので compose down -v で戻せる"

PASS=0
FAIL=0

require() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "missing dependency: $1"
    exit 2
  }
}

# $1=期待する判定(pass|ask|deny) $2=ラベル $3=コマンド $4=サンドボックス外指定(既定 false)
# $5=description(既定 空)。承認を要する経路では 80 バイト以上ないと deny になる
assert_decision() {
  local expected="$1" label="$2" command="$3" escape="${4:-false}" description="${5:-}"
  local payload got
  payload=$(jq -cn --arg c "${command}" --arg d "${description}" --argjson e "${escape}" \
    '{tool_input: {command: $c, description: $d, dangerouslyDisableSandbox: $e}}')
  got=$(printf '%s' "${payload}" | bash "${GUARD}" 2>/dev/null |
    jq -r '.hookSpecificOutput.permissionDecision // empty' 2>/dev/null)
  # 何も返さない = 素通り
  [[ -z "${got}" ]] && got=pass
  if [[ "${got}" == "${expected}" ]]; then
    echo "  ok: ${label} (${got})"
    PASS=$((PASS + 1))
  else
    echo "  FAIL: ${label} (expected=${expected} actual=${got})"
    FAIL=$((FAIL + 1))
  fi
}

require jq
[[ -f "${GUARD}" ]] || {
  echo "guard not found: ${GUARD}"
  exit 2
}

echo "case 1: 日常のビルド・テストは素通りする"
assert_decision pass "go test" 'go test ./... -count=1'
assert_decision pass "gofmt" 'gofmt -l .'
assert_decision pass "golangci-lint" 'golangci-lint run ./...'
assert_decision pass "通常の push" 'git push origin feature/x'
assert_decision pass "git -C は無害なので通す" 'git -C /tmp/repo status'
assert_decision pass "ループ内の gh pr list" 'for r in a b; do gh pr list -R o/$r; done'
assert_decision pass "gh api の GET" 'gh api repos/o/r/pulls'
assert_decision pass "gh repo view" 'gh repo view foo/bar'

echo "case 2: force push はフラグの位置を問わず deny"
assert_decision deny "先頭に --force" 'git push --force origin master'
assert_decision deny "末尾に --force" 'git push origin master --force'
assert_decision deny "末尾に -f" 'git push origin master -f'
assert_decision deny "git -C 経由" 'git -C /r push --force'
assert_decision pass "--force-with-lease は許可" 'git push --force-with-lease origin master'

echo "case 3: 作業ツリー・履歴の破壊は deny"
assert_decision deny "reset --hard" 'git reset --hard HEAD~1'
assert_decision deny "reset --hard 引数なし" 'git reset --hard'
assert_decision pass "reset (soft)" 'git reset HEAD~1'
assert_decision pass "reset --soft" 'git reset --soft HEAD~1'
assert_decision deny "clean -fd" 'git clean -fd'
assert_decision deny "clean --force" 'git clean --force -d'
assert_decision pass "clean -n は dry-run" 'git clean -n'
assert_decision deny "checkout -- でファイルの変更を捨てる" 'git checkout -- src/a.go'
assert_decision deny "checkout . で全変更を捨てる" 'git checkout .'
assert_decision deny "checkout -f" 'git checkout -f main'
assert_decision deny "checkout --force" 'git checkout main --force'
assert_decision deny "checkout -qf（短いフラグの束）" 'git checkout -qf main'
assert_decision deny "checkout <ref> <path> は -- なしでも変更を捨てる" 'git checkout HEAD src/a.go'
assert_decision pass "checkout -b <name> <start>" 'git checkout -b feature/x origin/main'
assert_decision pass "checkout --track" 'git checkout --track origin/feature/x'
assert_decision pass "checkout --track -b <name> <start>" 'git checkout --track -b feat origin/feat'
assert_decision pass "checkout の出力をリダイレクト" 'git checkout main 2>&1'
assert_decision pass "checkout -b の出力を捨てる" 'git checkout -b x origin/main >/dev/null'
assert_decision pass "リダイレクト先が空白の後" 'git checkout main > /dev/null 2>&1'
# メッセージは外さない（引用符の解析の食い違いですり抜けないよう、誤検知に倒す）
assert_decision deny "コミットメッセージで restore に触れると止まる" 'git commit -m "docs: git restore file の扱いを書く"'
assert_decision deny "コミットメッセージで checkout -- に触れると止まる" "git commit -m 'git checkout -- を止める'"
assert_decision pass "git コマンドに触れないコミットメッセージ" 'git commit -m "docs: 変更を捨てる操作の扱いを書く"'
assert_decision deny "メッセージ内のコマンド置換は実行される" 'git commit -m "$(git restore src/a.go)"'
assert_decision deny "メッセージ内のバッククォートも実行される" 'git commit -m "`git stash drop`"'
assert_decision deny "外側のダブルクォート内のシングルクォートは展開される" "sh -c \"git commit -m '\$(git restore src/a.go)'\""
assert_decision deny "引用符の入れ子で区切りを偽る" "echo \"x -m 'y\" ; git restore src/a.go ; echo \"z'\""
assert_decision deny "シングルクォートで区切りを偽る" "echo 'x -m \"y' ; git restore src/a.go ; echo '\"'"
assert_decision deny "パスの直後にリダイレクトを続けても捨てる操作" 'git checkout main src/a.go>out.txt'
assert_decision deny "--message= で stash drop に触れると止まる" 'git commit --message="git stash drop を止める"'
assert_decision pass "checkout でブランチを切り替える" 'git checkout main'
assert_decision pass "checkout -b" 'git checkout -b feature/x'
assert_decision pass "checkout -b の名前に f を含む" 'git checkout -b fix-foo'
assert_decision deny "restore でファイルの変更を捨てる" 'git restore src/a.go'
assert_decision deny "restore --worktree" 'git restore --staged --worktree src/a.go'
assert_decision deny "restore -W" 'git restore -W src/a.go'
assert_decision pass "restore --staged はステージを外すだけ" 'git restore --staged src/a.go'
assert_decision pass "restore -S はステージを外すだけ" 'git restore -S src/a.go'
assert_decision deny "restore を2回呼び、片方だけ --staged" 'git restore --staged a.go && git restore b.go'
assert_decision pass "restore --staged を2回" 'git restore --staged a.go; git restore -S b.go'
assert_decision deny "switch --discard-changes" 'git switch --discard-changes main'
assert_decision deny "switch -f" 'git switch -f main'
assert_decision deny "switch -qf（短いフラグの束）" 'git switch -qf main'
assert_decision pass "switch でブランチを切り替える" 'git switch main'
assert_decision pass "switch -c の名前に f を含む" 'git switch -c fix-foo'
assert_decision deny "stash drop" 'git stash drop stash@{0}'
assert_decision deny "stash clear" 'git stash clear'
assert_decision pass "stash で退避する" 'git stash'
assert_decision pass "stash pop" 'git stash pop'
assert_decision pass "stash list" 'git stash list'
assert_decision deny "filter-repo" 'git filter-repo --path x'
assert_decision deny "filter-branch" 'git filter-branch --tree-filter x HEAD'
assert_decision deny "gh repo delete" 'gh repo delete foo/bar'

echo "case 4: 認証情報と書き込み系の扱いは ask"
assert_decision ask "gh auth token の埋め込み" 'GH_TOKEN=$(gh auth token) zizmor .'
assert_decision ask "gh secret set" 'gh secret set FOO --body bar'
assert_decision ask "gh api の書き込み" 'gh api -X DELETE repos/o/r/x'
assert_decision ask "git -c" 'git -c core.pager=sh log'
assert_decision ask "GIT_SSH_COMMAND" 'GIT_SSH_COMMAND=x git fetch'
assert_decision ask "--upload-pack" 'git fetch origin --upload-pack=evil'

echo "case 5: ヒアドキュメント本文は実行対象ではないので検査しない"
assert_decision pass "本文に force フラグ" \
  $'cat > $TMPDIR/m.txt <<\'EOF\'\nfeat: force push を禁止する\ngit push origin master --force を捕まえる\nEOF\ngit commit -F $TMPDIR/m.txt'
assert_decision pass "本文に reset --hard" \
  $'python3 - <<\'PY\'\n# git reset --hard の説明\nPY'
assert_decision deny "本文の後ろにある本物の force push" \
  $'cat > $TMPDIR/m.txt <<\'EOF\'\n説明文\nEOF\ngit push --force origin main'

echo "case 6: 引数の切り出しは区切りをまたがない"
assert_decision pass "他コマンドの -f は force ではない" 'git push origin main && grep -f patterns.txt log'
assert_decision deny "本物の force + 他コマンドの -f" 'git push origin main --force && grep -f patterns.txt log'
assert_decision pass "コミットメッセージ内の言及" 'git commit -m "docs: --force の危険性を書く"'

echo "case 7: 解析できない入力は fail-closed で ask"
got=$(printf 'not json at all' | bash "${GUARD}" 2>/dev/null |
  jq -r '.hookSpecificOutput.permissionDecision // empty' 2>/dev/null)
if [[ "${got}" == "ask" ]]; then
  echo "  ok: 壊れた入力 (ask)"
  PASS=$((PASS + 1))
else
  echo "  FAIL: 壊れた入力 (expected=ask actual=${got:-none})"
  FAIL=$((FAIL + 1))
fi

# 承認ダイアログに出るのは description だけなので、説明が薄いまま承認を求めるのを
# 止める。deny なのは理由がモデルに返り、説明を書き直させられるためである。
# 対象は実際に承認を要する経路に限る。サンドボックス内で完結するコマンドは
# 自動許可でプロンプトが出ないので、ここで縛ると摩擦だけが増える。
echo "case 8: 承認を要する経路は説明が無いと deny"
assert_decision deny "サンドボックス外の削除・説明なし" 'rm -r build' true
assert_decision deny "サンドボックス外の削除・説明が短い" 'rm -r build' true '掃除'
assert_decision ask "サンドボックス外の削除・説明が十分" 'rm -r build' true "${DESC_OK}"
assert_decision deny "docker exec・説明が短い" 'docker exec -i pg-1 psql -c "select 1"' false 'DB確認'
assert_decision pass "docker exec・説明が十分" 'docker exec -i pg-1 psql -c "select 1"' false "${DESC_OK}"
assert_decision deny "docker compose exec・説明が短い" 'docker compose exec -T db psql' false '確認'
assert_decision deny "docker compose up -d・説明が短い" 'docker compose up -d' false '起動'
assert_decision deny "docker cp・説明が短い" 'docker cp ./x.sql pg-1:/tmp/x.sql' false '転送'

echo "case 9: 読み取り専用とサンドボックス内は説明を求めない"
assert_decision pass "docker ps" 'docker ps --format json'
assert_decision pass "docker compose ps" 'docker compose ps'
assert_decision pass "docker logs" 'docker logs pg-1 --tail 20'
assert_decision pass "サンドボックス内の npm run" 'npm run test:integration 2>&1 | tail -50'
assert_decision pass "サンドボックス内の go test" 'go test ./... -count=1'
# 単語の一部を拾わないこと。execute や runner は exec / run ではない
assert_decision pass "docker という語を含むだけの文字列" 'grep -rn docker-compose.yml .'

echo "case 10: 閾値は 80 バイト。境界を跨ぐところで判定が変わる"
DESC_79=$(printf 'a%.0s' $(seq 1 79))
DESC_80=$(printf 'a%.0s' $(seq 1 80))
assert_decision deny "79 バイト" 'rm -r build' true "${DESC_79}"
assert_decision ask "80 バイト" 'rm -r build' true "${DESC_80}"

echo "case 11: 破壊的操作の deny は説明の有無より優先する"
assert_decision deny "force push は説明があっても deny" 'git push --force origin main' false "${DESC_OK}"
assert_decision deny "reset --hard は説明があっても deny" 'git reset --hard HEAD~1' false "${DESC_OK}"

# git/gh は excludedCommands でサンドボックス外に出るが、cd・-C・パイプが混ざると
# 呼び出し全体がサンドボックス内に残る。プロジェクト配下なら呼び出しを分ければ
# escape は要らないので、承認を求める前に突き返す。プロジェクト外のリポジトリは
# 分けても外に出られないため対象外。
export CLAUDE_PROJECT_DIR=/proj
echo "case 12: プロジェクト配下の git/gh の escape は呼び出しを分けさせる"
assert_decision deny "cd 絶対パス && git" 'cd /proj/repo && git commit -m x' true "${DESC_OK}"
assert_decision deny "cd 相対パス && git" 'cd repo && git status' true "${DESC_OK}"
assert_decision deny "git -C プロジェクト配下" 'git -C /proj/repo push origin main' true "${DESC_OK}"
assert_decision deny "git の出力を head に渡す" 'git log --oneline | head -5' true "${DESC_OK}"
assert_decision deny "gh の出力を grep に渡す" 'gh pr view 1 2>&1 | grep -v x' true "${DESC_OK}"
assert_decision pass "プロジェクト外への cd" 'cd ~/.local/share/chezmoi && git commit -m x' true "${DESC_OK}"
assert_decision pass "プロジェクト外への git -C" 'git -C /Users/x/dotfiles log | head' true "${DESC_OK}"
assert_decision pass "前方一致だけの別ディレクトリ" 'cd /proj2/x && git status' true "${DESC_OK}"
# 行き先を解決できないときは分けて済むと言い切れないので、突き返さない
assert_decision pass "変数の行き先" 'cd "$W" && git status' true "${DESC_OK}"
assert_decision pass "変数の git -C" 'git -C $WT log | head' true "${DESC_OK}"
assert_decision ask "親ディレクトリへ出る相対パス" 'cd ../other-repo && git push' true "${DESC_OK}"
assert_decision pass "cd -" 'cd - && git status' true "${DESC_OK}"
assert_decision deny "下る相対パス" 'cd ./repo && git status' true "${DESC_OK}"
assert_decision pass "git を含まないパイプ" 'npm run test:e2e 2>&1 | tail -20' true "${DESC_OK}"
assert_decision pass "escape なしは対象外" 'cd /proj/repo && git status'

# 認証情報を読み込む escape は日常の承認に埋もれやすいので、理由文の先頭で知らせる
# $1=期待する警告の有無(warn|plain) $2=ラベル $3=コマンド
assert_warning() {
  local expected="$1" label="$2" command="$3" payload reason got=plain
  payload=$(jq -cn --arg c "${command}" --arg d "${DESC_OK}" \
    '{tool_input: {command: $c, description: $d, dangerouslyDisableSandbox: true}}')
  reason=$(printf '%s' "${payload}" | bash "${GUARD}" 2>/dev/null |
    jq -r '.hookSpecificOutput.permissionDecisionReason // empty' 2>/dev/null)
  [[ "${reason}" == "⚠"* ]] && got=warn
  if [[ "${got}" == "${expected}" ]]; then
    echo "  ok: ${label} (${got})"
    PASS=$((PASS + 1))
  else
    echo "  FAIL: ${label} (expected=${expected} actual=${got})"
    FAIL=$((FAIL + 1))
  fi
}

echo "case 13: 認証情報に触れる escape は理由文の先頭で警告する"
assert_warning warn "direnv exec" 'direnv exec . python3 run.py'
assert_warning warn ".envrc の source" 'source ./.envrc && python3 run.py'
assert_warning warn ".env_prod のコピー" 'cp .env_diagnostics .env_prod'
assert_warning warn ".ssh の一覧" 'ls -la ~/.ssh/'
assert_warning warn "gh auth token" 'GH_TOKEN=$(gh auth token) zizmor .'
assert_warning plain "通常のテスト" 'go test ./...'
assert_warning plain "名前に .env を含むだけのファイル" 'cat docs/README.env.md'

# 単独で実行したときだけ通す。後ろに処理を足せる形は今までどおり承認を求める
echo "case 14: herdr の見るだけの操作は escape でも素通りする"
assert_decision pass "hc read" 'hc read t7 --lines 200' true
assert_decision pass "hc wait" 'hc wait --children any --timeout 600' true
assert_decision pass "hc get" 'hc get t7 --json' true
assert_decision pass "hc ls" 'hc ls' true
assert_decision pass "herdr-app ls" 'herdr-app ls' true
assert_decision ask "知らない引数" 'hc read t7 --on=box' true "${DESC_OK}"
assert_decision ask "hc send" 'hc send t7 yes' true "${DESC_OK}"
assert_decision ask "hc keys" 'hc keys t7 enter' true "${DESC_OK}"
assert_decision ask "hc kill" 'hc kill t7' true "${DESC_OK}"
assert_decision ask "hc run" 'hc run claude' true "${DESC_OK}"
assert_decision ask "herdr-app do" 'herdr-app do tab.close' true "${DESC_OK}"
assert_decision ask "前方一致だけの別コマンド" 'hc readx t7' true "${DESC_OK}"
assert_decision ask "別の場所の hc は素通りしない" './hc read t7' true "${DESC_OK}"
assert_decision ask "環境変数の前置き" 'PATH=/tmp/x hc read t7' true "${DESC_OK}"
assert_decision ask "別のマシンへの接続" 'hc read box/t7' true "${DESC_OK}"
assert_decision ask "; で連結" 'hc read t7; rm -rf x' true "${DESC_OK}"
assert_decision ask "&& で連結" 'hc ls && hc kill t7' true "${DESC_OK}"
assert_decision ask "パイプ" 'hc read t7 | sh' true "${DESC_OK}"
assert_decision ask "コマンド置換" 'hc read $(hc kill t7)' true "${DESC_OK}"
assert_decision ask "リダイレクト" 'hc read t7 > x.sh' true "${DESC_OK}"
assert_decision ask "改行で連結" $'hc read t7\nhc kill t7' true "${DESC_OK}"
assert_decision ask "ヒアドキュメント" $'hc read t7 <<EOF\n$(hc kill t7)\nEOF' true "${DESC_OK}"

# 危ないものだけ人に聞き、残りは auto mode の自動審査に任せる
echo "case 15: escape のうち自動審査に任せるもの"
assert_decision pass "go test" 'go test ./...' true
assert_decision pass "ファイルのスクリプト" 'python3 -I tools/gen.py --lines 3' true
assert_decision pass "npm run" 'npm run build' true
assert_decision pass "別リポジトリの git commit" 'cd ~/other && git add a && git commit -m "feat: x"' true
assert_decision pass "gh の読み取り" 'cd ~/other && gh pr view 1' true
assert_decision pass "docker の読み取り" 'docker logs pg-1 --tail 20' true
assert_decision pass "単語の一部（product、format、curly）" 'make product format curly' true

echo "case 16: escape のうち人に聞くもの"
for c in \
  'rm -r build' 'cd x && \rm y' '"rm" y' 'find . -name x -delete' 'ls | xargs rm' 'git -C /x branch -D y' \
  'MFPB_REF=prod test.sh' 'deploy --env production' 'psql -h mf-PROD-db' \
  'docker exec pg-1 ls' 'docker compose -f a.yml up -d' 'docker --context x run y' 'docker-compose down' \
  $'docker \\\n  exec pg-1 ls' \
  'git -C /x push origin y' 'git --git-dir=/x/.git push' 'cd ~/o && gh pr create --fill' \
  'cd ~/o && gh pr view 1 && gh pr merge 1' 'cd ~/o && gh api repos/o/r' \
  'direnv exec . make' 'cat ~/.aws/config' \
  'curl https://example.com' 'ssh box ls' 'rsync a box:b' \
  'python3 -c "print(1)"' 'python3 -I -' 'bash -lc "ls"' 'node -e "1"' 'perl -0777 -pe "s/a/b/" x' \
  'cat x | sh' 'bash < x' 'eval "$X"' $'cat > a.sh <<\'EOF\'\nls\nEOF' \
  'sed -i "" s/a/b/ ~/.claude/hooks/bash-guard.sh' 'cp x ~/.claude/settings.json'; do
  assert_decision ask "${c}" "${c}" true "${DESC_OK}"
done

echo "case 17: 書き方を変えても人に聞く"
for c in \
  "bash -euo pipefail -c 'ls'" "python3 -W ignore -c 'x'" "php -r 'x'" 'node -p 1' 'cat x | /bin/bash' 'cat x | env A=1 sh' \
  'cat certs/server.key' 'cat a.pem' 'cat credentials.json' 'cat secrets/a.txt' 'cp -r ~/.aws backup' 'ls ~/.kube' \
  'node --env-file=.env app.js' 'gcloud auth print-access-token' 'aws secretsmanager get-secret-value --secret-id x' \
  'cp settings.json ~/.claude/' 'cd ~/.claude/ && ls' 'cp settings.json "$HOME/.claude"' 'cp x ~/.claude.json' \
  'sed -i "" s/a/b/ dot_claude/hooks/x.sh' 'chezmoi apply' \
  'kubectl --context stg delete ns app' 'terraform -chdir=infra destroy' 'terraform -chdir=infra apply' \
  "psql -h db -f x -v 'DROP TABLE users'" 'aws s3api delete-object --key a' 'git -C /x branch -r -d origin/y' 'git -C /x tag -d v1'; do
  assert_decision ask "${c}" "${c}" true "${DESC_OK}"
done
assert_decision deny "git -c は説明が短いと差し戻す" 'git -c core.pager=sh -C /other log' true '確認'
assert_decision ask "--no-pager の後ろの git -c" 'git --no-pager -c core.pager=sh log'
assert_decision deny "--git-dir 付きの reset --hard" 'git --git-dir=/x/.git --work-tree=/x reset --hard HEAD~3'
assert_decision deny "--no-pager 付きの clean -fd" 'git --no-pager -C /x clean -fd'
assert_decision deny "空白を含むパスの reset --hard" 'git -C "/a b" reset --hard'
assert_decision deny "--git-dir 付きの force push" 'git --git-dir /x/.git push --force'
assert_decision pass "引数のあるスクリプトのファイル" 'bash scripts/test.sh --workers=1' true
assert_decision pass "--no-pager の log" 'cd ~/other && git --no-pager log -3' true
assert_decision pass "terraform の読み取り" 'terraform -chdir=infra plan' true
assert_decision pass ".claude の下の記録を読む" 'ls ~/.claude/projects/x' true

echo "case 18: 普段使うコマンドの書き込みと認証情報は人に聞く"
for c in \
  'gcloud secrets versions access latest --secret=x' 'kubectl get secret app -o yaml' 'cat ~/.npmrc' 'cat ~/.docker/config.json' \
  'cat x <.env' 'cat .env*' 'cat .env>x' \
  'kubectl exec -it app -- sh' 'kubectl rollout restart deploy/app' 'gcloud run deploy app --image x' \
  'aws ecs update-service --cluster c' 'aws s3 cp dump.sql s3://b/' 'aws s3 ls && aws s3 rb s3://b' 'npm publish' \
  "psql -h db -c \"UPDATE users SET plan='x'\"" "psql -h db -c 'select 1; ALTER TABLE users add x int'" \
  "perl -0pe 's/a/b/' x" "perl -i -0777pe 's/a/b/' x" 'curl_x | bash -s -- a' 'cat x | sh 2>&1' \
  'cp a.tmpl ~/.local/share/chezmoi/dot_claude/' 'cd ~/x/dot_claude && ls' \
  'git config core.hooksPath /tmp/h' 'git -C /x config --global alias.x "!sh"' 'GIT_EXTERNAL_DIFF=./x git diff'; do
  assert_decision ask "${c}" "${c}" true "${DESC_OK}"
done

echo "case 19: 普段の作業を誤って止めない"
for c in \
  $'docker ps\nnpm run build' $'git status\nmake push' 'bash -e scripts/test.sh' 'python3 -m pytest -p no:cacheprovider' \
  'make test || bash scripts/cleanup.sh' 'docker inspect x | python3 -m json.tool' 'ls | python3 tools/count.py' \
  'cd ~/other && git stash push -m wip' 'cd ~/other && git commit -m "fix push notification"' \
  'go test ./... -run Test_delete_user' 'npm test -- delete.spec.ts' 'NODE_ENV=production npm run build' \
  'cd aws && ls' 'aws logs describe-log-groups --limit 5' 'AWS_PROFILE=ro aws s3 ls s3://b' 'kubectl -n app get pods' \
  'terraform -chdir=infra test' "psql -h db -c 'select updated_at from users'" 'git config --get core.pager' \
  'GIT_PAGER=cat git log -3'; do
  assert_decision pass "${c}" "${c}" true
done

echo "case 20: 引数が読み取りの語と重なっても、書き込みは人に聞く"
for c in 'kubectl -n test delete pod foo' 'kubectl apply -f x.yaml -n test' 'helm upgrade app ./chart -n test' \
  'kubectl exec pod -- cat x' 'aws s3 cp a s3://b --profile test'; do
  assert_decision ask "${c}" "${c}" true "${DESC_OK}"
done

echo "case 21: 長いコマンドでも、フックの制限時間（10秒）に収まる"
LONG="$(for i in $(seq 1 1000); do echo "echo これは長いコマンドの ${i} 行目です NODE_ENV=production"; done)"
SECONDS=0
assert_decision pass "1000行・サンドボックス内" "${LONG}"
assert_decision ask "1000行・末尾の削除" "${LONG}"$'\nrm -r x' true "${DESC_OK}"
if [[ "${SECONDS}" -lt 10 ]]; then
  echo "  ok: 2回で ${SECONDS} 秒"
  PASS=$((PASS + 1))
else
  echo "  FAIL: 2回で ${SECONDS} 秒かかった"
  FAIL=$((FAIL + 1))
fi

echo
echo "pass=${PASS} fail=${FAIL}"
[[ "${FAIL}" -eq 0 ]]
