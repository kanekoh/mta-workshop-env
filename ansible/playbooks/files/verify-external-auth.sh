#!/bin/bash
# External OIDC (Keycloak) で kube-apiserver に認証できるかを検証する。
#   1. Keycloak から ID トークンを取得（password grant / openshift-cli クライアント）
#   2. SelfSubjectReview で kube-apiserver が認識したユーザー名・グループを確認
#   3. cluster-admin はノード一覧取得可 (200)、一般ユーザーは不可 (403) であることを確認
#
# 必須環境変数:
#   TOKEN_URL CLIENT_ID API_URL ADMIN_USER ADMIN_PASS
# 任意:
#   TEST_USER TEST_PASS   一般ユーザー検証（未設定ならスキップ）
#   WAIT_SECONDS          Provider 反映待ちの最大秒数（デフォルト 1200）
#   EXPECT_USERNAME       kube-apiserver が認識するユーザー名がこの値になるまで待つ
#                         （Provider 再作成直後は旧設定のまま認証が通るため）
#
# 出力: 最終行に JSON（Ansible でパース）
set -uo pipefail

WAIT_SECONDS="${WAIT_SECONDS:-1200}"

get_id_token() {
    curl -sS --max-time 20 -X POST "$TOKEN_URL" \
        --data-urlencode "grant_type=password" \
        --data-urlencode "client_id=${CLIENT_ID}" \
        --data-urlencode "username=$1" \
        --data-urlencode "password=$2" \
        --data-urlencode "scope=openid profile email" | jq -r '.id_token // empty'
}

# $1: token → stdout: "<http_code> <body>"
self_subject_review() {
    local body code
    body=$(curl -sk --max-time 20 -w '\n%{http_code}' -X POST \
        -H "Authorization: Bearer $1" -H "Content-Type: application/json" \
        -d '{"apiVersion":"authentication.k8s.io/v1","kind":"SelfSubjectReview"}' \
        "${API_URL%/}/apis/authentication.k8s.io/v1/selfsubjectreviews")
    code=$(echo "$body" | tail -n1)
    echo "$code"
    echo "$body" | sed '$d'
}

list_nodes_code() {
    curl -sk --max-time 20 -o /dev/null -w '%{http_code}' \
        -H "Authorization: Bearer $1" "${API_URL%/}/api/v1/nodes?limit=1"
}

deadline=$(( $(date +%s) + WAIT_SECONDS ))
admin_code=""
admin_review=""
while :; do
    token=$(get_id_token "$ADMIN_USER" "$ADMIN_PASS")
    if [ -z "$token" ]; then
        echo "WARN: Keycloak から ID トークンを取得できません（ユーザー: ${ADMIN_USER}）" >&2
    else
        out=$(self_subject_review "$token")
        admin_code=$(echo "$out" | head -n1)
        admin_review=$(echo "$out" | sed '1d')
        if [ "$admin_code" = "201" ]; then
            seen_user=$(echo "$admin_review" | jq -r '.status.userInfo.username // empty')
            if [ -z "${EXPECT_USERNAME:-}" ] || [ "$seen_user" = "$EXPECT_USERNAME" ]; then
                break
            fi
            echo "INFO: 認識ユーザー名が旧設定のままです (${seen_user})。kube-apiserver への反映待ち..." >&2
        else
            echo "INFO: kube-apiserver がまだトークンを受け付けません (HTTP ${admin_code})。待機中..." >&2
        fi
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
        jq -cn --arg code "$admin_code" --arg user "${seen_user:-}" '{ok:false, reason:"timeout waiting for external auth provider", admin_http:$code, admin_username:$user}'
        exit 0
    fi
    sleep 30
done

admin_nodes=$(list_nodes_code "$token")
admin_user=$(echo "$admin_review" | jq -c '.status.userInfo // {}')

test_user='{}'
test_nodes=""
test_code=""
if [ -n "${TEST_USER:-}" ] && [ -n "${TEST_PASS:-}" ]; then
    ttoken=$(get_id_token "$TEST_USER" "$TEST_PASS")
    if [ -n "$ttoken" ]; then
        out=$(self_subject_review "$ttoken")
        test_code=$(echo "$out" | head -n1)
        test_user=$(echo "$out" | sed '1d' | jq -c '.status.userInfo // {}' 2>/dev/null || echo '{}')
        test_nodes=$(list_nodes_code "$ttoken")
    fi
fi

jq -cn \
    --argjson admin_user "$admin_user" --arg admin_nodes "$admin_nodes" \
    --argjson test_user "$test_user" --arg test_code "$test_code" --arg test_nodes "$test_nodes" \
    '{ok:true, admin:{userInfo:$admin_user, nodes_http:$admin_nodes},
      test:{userInfo:$test_user, review_http:$test_code, nodes_http:$test_nodes}}'
