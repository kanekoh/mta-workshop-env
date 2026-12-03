#!/bin/bash
###############################################################################
# ROSA HCP External Authentication ヘルパー
#
# External Auth 有効クラスターでは組み込み OAuth / htpasswd が使えないため、
# 初期構築や Keycloak 障害時のアクセスには break-glass credential (kubeconfig) を使う。
#
# deploy.sh から source して使う関数:
#   ensure_break_glass_kubeconfig <cluster_name>   有効な kubeconfig を用意し KUBECONFIG を export
#
# 単体実行:
#   ./scripts/external-auth.sh kubeconfig [cluster]  break-glass kubeconfig を用意してパスを表示
#   ./scripts/external-auth.sh status     [cluster]  external auth provider / break-glass 一覧
#   ./scripts/external-auth.sh login-help [cluster]  oc login (oc-oidc) コマンド例を表示
#   ./scripts/external-auth.sh credentials [cluster] ユーザー名・パスワード・URL を表示（要 source ./env.sh）
#   ./scripts/external-auth.sh rosa <args...>        rosa をクラスター作成者（RHCS SA）として実行
#
# 権限について:
#   Terraform はクラスターを RHCS サービスアカウント (RHCS_CLIENT_ID) で作成するため、
#   クラスターの所有者は SA になる。rosa CLI に個人アカウントでログインしていると、
#   組織管理者でない限り break-glass / external-auth-provider の作成が 403 になる。
#   そのため本スクリプトの rosa 操作は SA でログインした専用 OCM 設定
#   (.rosa-demo/ocm-sa.json, OCM_CONFIG) で実行する（個人の rosa login には影響しない）。
#
#   cluster 省略時: terraform/cluster の output cluster_name
#
# 環境変数:
#   BREAK_GLASS_EXPIRATION  有効期限（10m〜24h, デフォルト 24h）
#   BREAK_GLASS_USERNAME    break-glass のユーザー名（省略時は ROSA が自動採番）
#   KEYCLOAK_REALM          デフォルト openshift
###############################################################################

_EA_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_EA_ROOT_DIR="$(cd "${_EA_SCRIPT_DIR}/.." && pwd)"
_EA_STATE_DIR="${_EA_ROOT_DIR}/.rosa-demo"

_ea_info()  { echo -e "\033[0;34m[INFO]\033[0m $1"; }
_ea_ok()    { echo -e "\033[0;32m[SUCCESS]\033[0m $1"; }
_ea_warn()  { echo -e "\033[1;33m[WARNING]\033[0m $1"; }
_ea_error() { echo -e "\033[0;31m[ERROR]\033[0m $1" >&2; }

# rosa をクラスター作成者（RHCS SA）として実行する
# RHCS_CLIENT_ID / RHCS_CLIENT_SECRET 未設定時は現在の rosa login のまま実行
_ea_rosa() {
    if [ -n "${RHCS_CLIENT_ID:-}" ] && [ -n "${RHCS_CLIENT_SECRET:-}" ]; then
        local cfg="${_EA_STATE_DIR}/ocm-sa.json"
        mkdir -p "$_EA_STATE_DIR"
        if ! OCM_CONFIG="$cfg" rosa whoami >/dev/null 2>&1; then
            OCM_CONFIG="$cfg" rosa login --client-id "$RHCS_CLIENT_ID" --client-secret "$RHCS_CLIENT_SECRET" >/dev/null 2>&1 || {
                _ea_error "RHCS サービスアカウントで rosa login できませんでした（RHCS_CLIENT_ID / RHCS_CLIENT_SECRET を確認）"
                return 1
            }
            chmod 600 "$cfg" 2>/dev/null || true
        fi
        OCM_CONFIG="$cfg" rosa "$@"
    else
        rosa "$@"
    fi
}

break_glass_kubeconfig_path() {
    echo "${_EA_STATE_DIR}/${1}-break-glass.kubeconfig"
}

_ea_bg_ids() {
    _ea_rosa list break-glass-credentials -c "$1" -o json 2>/dev/null | jq -r '.[]?.id // empty' 2>/dev/null
}

# 有効な break-glass kubeconfig を用意して KUBECONFIG を export する
ensure_break_glass_kubeconfig() {
    local cluster="$1"
    if [ -z "$cluster" ]; then
        _ea_error "ensure_break_glass_kubeconfig: クラスター名が指定されていません"
        return 1
    fi
    local kubeconfig
    kubeconfig="$(break_glass_kubeconfig_path "$cluster")"
    mkdir -p "$_EA_STATE_DIR"

    # 既存 kubeconfig が有効ならそれを使う（有効期限切れ・失効なら作り直す）
    if [ -s "$kubeconfig" ] && KUBECONFIG="$kubeconfig" oc whoami --request-timeout=15s >/dev/null 2>&1; then
        export KUBECONFIG="$kubeconfig"
        _ea_info "既存の break-glass kubeconfig を使用します: ${kubeconfig}"
        return 0
    fi

    _ea_info "break-glass credential を作成します（cluster: ${cluster}, expiration: ${BREAK_GLASS_EXPIRATION:-24h}）..."
    local before_ids
    before_ids="$(_ea_bg_ids "$cluster")"

    local args=(create break-glass-credential -c "$cluster" --expiration "${BREAK_GLASS_EXPIRATION:-24h}" --yes)
    if [ -n "${BREAK_GLASS_USERNAME:-}" ]; then
        args+=(--username "${BREAK_GLASS_USERNAME}")
    fi
    if ! _ea_rosa "${args[@]}"; then
        _ea_error "break-glass credential の作成に失敗しました"
        _ea_error "クラスターが External Auth 有効で作成されているか確認してください: rosa describe cluster -c ${cluster}"
        return 1
    fi

    # 新しく作成された ID を特定（作成前との差分）
    local new_id="" id
    for _ in $(seq 1 12); do
        for id in $(_ea_bg_ids "$cluster"); do
            if ! echo "$before_ids" | grep -qxF "$id"; then
                new_id="$id"
                break
            fi
        done
        [ -n "$new_id" ] && break
        sleep 5
    done
    if [ -z "$new_id" ]; then
        _ea_error "作成した break-glass credential の ID を特定できませんでした"
        _ea_error "  rosa list break-glass-credentials -c ${cluster}"
        return 1
    fi
    _ea_info "break-glass credential ID: ${new_id}（発行待ち）"

    # 発行（status=issued）されるまで kubeconfig 取得をリトライ
    local tmp
    tmp="$(mktemp)"
    for _ in $(seq 1 60); do
        if _ea_rosa describe break-glass-credential --id "$new_id" -c "$cluster" --kubeconfig > "$tmp" 2>/dev/null \
            && grep -q '^apiVersion:' "$tmp"; then
            install -m 600 "$tmp" "$kubeconfig"
            rm -f "$tmp"
            break
        fi
        sleep 10
    done
    rm -f "$tmp"
    if [ ! -s "$kubeconfig" ] || ! grep -q '^apiVersion:' "$kubeconfig"; then
        _ea_error "break-glass kubeconfig を取得できませんでした（ID: ${new_id}）"
        return 1
    fi

    # API 疎通確認（発行直後は数十秒かかることがある）
    for _ in $(seq 1 30); do
        if KUBECONFIG="$kubeconfig" oc whoami --request-timeout=15s >/dev/null 2>&1; then
            export KUBECONFIG="$kubeconfig"
            _ea_ok "break-glass kubeconfig を取得しました: ${kubeconfig}"
            _ea_info "  user: $(oc whoami 2>/dev/null)"
            return 0
        fi
        sleep 10
    done
    _ea_error "break-glass kubeconfig で API に接続できません: ${kubeconfig}"
    return 1
}

# break-glass kubeconfig を使って oc を実行（現在の oc コンテキストに依存しない・タイムアウト付き）
_ea_oc() {
    local cluster="$1"; shift
    local kc
    kc="$(break_glass_kubeconfig_path "$cluster")"
    if [ -s "$kc" ]; then
        KUBECONFIG="$kc" oc --request-timeout=15s "$@"
    else
        oc --request-timeout=15s "$@"
    fi
}

_ea_default_cluster() {
    (cd "${_EA_ROOT_DIR}/terraform/cluster" 2>/dev/null && terraform output -raw cluster_name 2>/dev/null) || true
}

_ea_main() {
    set -e
    local cmd="${1:-}"
    # rosa パススルー（クラスター名解決不要）
    if [ "$cmd" = "rosa" ]; then
        shift
        _ea_rosa "$@"
        return $?
    fi
    local cluster="${2:-}"
    [ -z "$cluster" ] && cluster="$(_ea_default_cluster)"
    if [ -z "$cmd" ] || [ -z "$cluster" ]; then
        sed -n '2,25p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
        [ -z "$cluster" ] && [ -n "$cmd" ] && _ea_error "クラスター名を特定できません。引数で指定してください。"
        exit 1
    fi

    case "$cmd" in
        kubeconfig)
            ensure_break_glass_kubeconfig "$cluster"
            echo ""
            echo "export KUBECONFIG=$(break_glass_kubeconfig_path "$cluster")"
            ;;
        status)
            echo "== rosa describe cluster (External Auth) =="
            _ea_rosa describe cluster -c "$cluster" -o json 2>/dev/null \
                | jq '{name, state, external_auth_config: (.external_auth_config // null)}' || true
            echo ""
            echo "== External auth providers =="
            _ea_rosa list external-auth-providers -c "$cluster" || true
            echo ""
            echo "== Break-glass credentials =="
            _ea_rosa list break-glass-credentials -c "$cluster" || true
            ;;
        login-help)
            local api issuer_host
            api="$(_ea_rosa describe cluster -c "$cluster" -o json 2>/dev/null | jq -r '.api.url // empty')"
            issuer_host="$(_ea_oc "$cluster" get route keycloak -n keycloak -o jsonpath='{.spec.host}' 2>/dev/null || true)"
            echo "oc login ${api:-<API_URL>} --exec-plugin=oc-oidc \\"
            echo "  --issuer-url=https://${issuer_host:-<keycloak-route>}/realms/${KEYCLOAK_REALM:-openshift} \\"
            echo "  --client-id=openshift-cli --extra-scopes=email,profile --callback-port=8080"
            ;;
        credentials)
            # ユーザー名とパスワードを表示（パスワードは env.sh の値。Keycloak 管理者はクラスターの Secret）
            local admin_user admin_pass user_pass user_count kc_pass issuer_host console
            admin_user="${EXTERNAL_AUTH_ADMIN_USERNAME:-cluster-admin}"
            admin_pass="${EXTERNAL_AUTH_ADMIN_PASSWORD:-${TF_VAR_cluster_admin_password:-}}"
            user_pass="${EXTERNAL_AUTH_USER_PASSWORD:-${TF_VAR_workshop_user_password:-}}"
            user_count="${TF_VAR_workshop_user_count:-0}"
            issuer_host="$(_ea_oc "$cluster" get route keycloak -n keycloak -o jsonpath='{.spec.host}' 2>/dev/null || true)"
            kc_pass="$(_ea_oc "$cluster" get secret keycloak-admin -n keycloak -o jsonpath='{.data.password}' 2>/dev/null | base64 -d 2>/dev/null || true)"
            console="$(_ea_rosa describe cluster -c "$cluster" -o json 2>/dev/null | jq -r '.console.url // empty')"
            if [ -z "$admin_pass" ]; then
                _ea_warn "パスワードが空です。env.sh を読み込んでから実行してください: source ./env.sh"
            fi
            echo "Console          : ${console:-<unknown>}"
            echo "cluster-admin    : ${admin_user} / ${admin_pass:-<未設定>}"
            if [ "$user_count" -gt 0 ] 2>/dev/null; then
                echo "一般ユーザー     : user1..user${user_count} / ${user_pass:-<未設定>}"
            fi
            echo "Keycloak 管理画面: https://${issuer_host:-<keycloak-route>}/admin/  admin / ${kc_pass:-<取得できません>}"
            ;;
        *)
            _ea_error "不明なコマンド: ${cmd}"
            exit 1
            ;;
    esac
}

# 直接実行された場合のみ CLI として動作（source 時は関数定義のみ）
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    _ea_main "$@"
fi
