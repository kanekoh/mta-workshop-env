#!/bin/bash
###############################################################################
# ocm-role.sh
#
# Red Hat Org × AWS アカウント向け ocm-role の冪等 create / delete。
# 2026-10 以降、ROSA クラスター作成にはリンク済み ocm-role が必須。
# （公式: https://access.redhat.com/articles/7137057）
#
# deploy.sh → ensure_ocm_role（無ければ作成・リンク）
# destroy.sh → remove_ocm_role（他クラスターが無ければ unlink・削除）
#
# Usage:
#   ./scripts/ocm-role.sh ensure
#   ./scripts/ocm-role.sh remove
#   source scripts/ocm-role.sh && ensure_ocm_role
#   source scripts/ocm-role.sh && remove_ocm_role
#
# Env:
#   OCM_ROLE_PREFIX   IAM role prefix（default: ManagedOpenShift）
#   KEEP_OCM_ROLE     remove 時に true なら削除スキップ（default: false）
###############################################################################

# deploy.sh / destroy.sh から source された場合に二重定義を避ける
if ! declare -F log_info >/dev/null 2>&1; then
    BLUE='\033[0;34m'
    GREEN='\033[0;32m'
    YELLOW='\033[1;33m'
    RED='\033[0;31m'
    NC='\033[0m'
    log_info()    { echo -e "${BLUE}[INFO]${NC} $1"; }
    log_success() { echo -e "${GREEN}[SUCCESS]${NC} $1"; }
    log_warning() { echo -e "${YELLOW}[WARNING]${NC} $1"; }
    log_error()   { echo -e "${RED}[ERROR]${NC} $1"; }
fi

_ocm_role_require_tools() {
    if ! command -v rosa >/dev/null 2>&1; then
        log_error "rosa CLI が見つかりません"
        return 1
    fi
    if ! command -v aws >/dev/null 2>&1; then
        log_error "aws CLI が見つかりません"
        return 1
    fi
    if ! command -v jq >/dev/null 2>&1; then
        log_error "jq が見つかりません（ocm-role 判定に必要）"
        return 1
    fi
    if ! rosa whoami >/dev/null 2>&1; then
        log_error "ROSA にログインしていません。先に rosa login を実行してください"
        return 1
    fi
    return 0
}

_ocm_role_aws_account() {
    aws sts get-caller-identity --query Account --output text 2>/dev/null
}

# 現在の AWS アカウントに紐づく ocm-role 一覧（JSON 配列）
_ocm_role_list_for_account() {
    local aws_account="$1"
    local roles_json
    roles_json=$(rosa list ocm-roles -o json 2>/dev/null || echo "[]")
    if [ -z "$roles_json" ] || [ "$roles_json" = "null" ]; then
        roles_json="[]"
    fi
    echo "$roles_json" | jq -c --arg acct "$aws_account" '
        [.[] | select((.RoleARN // .role_arn // "") | contains($acct))]
    '
}

_ocm_role_is_linked() {
    local linked
    linked=$(echo "$1" | jq -r '
        ((.Linked // .linked // "") | tostring | ascii_downcase) as $l
        | if $l == "yes" or $l == "true" then "yes"
          elif ((.Linked // .linked // false) == true) then "yes"
          else "no" end
    ')
    [ "$linked" = "yes" ]
}

_ocm_role_arn_of() {
    echo "$1" | jq -r '(.RoleARN // .role_arn // empty)'
}

# 同一 AWS アカウントに残っている ROSA クラスター数
_ocm_role_remaining_clusters() {
    local aws_account="$1"
    local clusters_json
    clusters_json=$(rosa list clusters -o json 2>/dev/null || echo "[]")
    if [ -z "$clusters_json" ] || [ "$clusters_json" = "null" ]; then
        clusters_json="[]"
    fi
    echo "$clusters_json" | jq -r --arg acct "$aws_account" '
        [.[] | select(
            ((.aws.account_id // "") == $acct)
            or ((.aws.sts.role_arn // "") | contains($acct))
            or ((.aws.sts.instance_iam_roles.worker_role_arn // "") | contains($acct))
            or ((.aws.sts.instance_iam_roles.control_plane_role_arn // "") | contains($acct))
            or ([.aws.sts.operator_iam_roles[]?.role_arn // empty] | map(contains($acct)) | any)
          )] | length
    '
}

ensure_ocm_role() {
    local prefix="${OCM_ROLE_PREFIX:-ManagedOpenShift}"
    local aws_account
    local roles
    local linked_arn
    local unlinked_arn
    local role_obj

    log_info "ocm-role の確認中（Org × AWS アカウント認可）..."

    _ocm_role_require_tools || return 1

    aws_account=$(_ocm_role_aws_account) || {
        log_error "AWS アカウント ID を取得できません"
        return 1
    }

    roles=$(_ocm_role_list_for_account "$aws_account")

    linked_arn=$(echo "$roles" | jq -r '
        .[]
        | select(
            ((.Linked // .linked // "") | tostring | ascii_downcase) == "yes"
            or ((.Linked // .linked // false) == true)
          )
        | (.RoleARN // .role_arn)
        | select(. != null and . != "")
    ' | head -n1)

    if [ -n "$linked_arn" ]; then
        log_success "リンク済み ocm-role を確認: ${linked_arn}"
        return 0
    fi

    unlinked_arn=$(echo "$roles" | jq -r '
        .[]
        | select(
            ((.Linked // .linked // "") | tostring | ascii_downcase) != "yes"
            and ((.Linked // .linked // false) != true)
          )
        | (.RoleARN // .role_arn)
        | select(. != null and . != "")
    ' | head -n1)

    if [ -n "$unlinked_arn" ]; then
        log_warning "ocm-role は存在するが未リンクです。リンクします: ${unlinked_arn}"
        if rosa link ocm-role --role-arn "${unlinked_arn}" --yes; then
            log_success "ocm-role をリンクしました: ${unlinked_arn}"
            return 0
        fi
        log_error "ocm-role のリンクに失敗しました"
        return 1
    fi

    log_info "リンク済み ocm-role がありません。作成します（prefix=${prefix}, profile=no-console）..."

    if ! rosa create ocm-role \
        --prefix "${prefix}" \
        --no-console \
        --mode auto \
        --yes; then
        log_error "ocm-role の作成に失敗しました"
        log_info "手動: rosa create ocm-role --no-console --mode auto --yes"
        log_info "参照: https://access.redhat.com/articles/7137057"
        return 1
    fi

    roles=$(_ocm_role_list_for_account "$aws_account")
    linked_arn=$(echo "$roles" | jq -r '
        .[]
        | select(
            ((.Linked // .linked // "") | tostring | ascii_downcase) == "yes"
            or ((.Linked // .linked // false) == true)
          )
        | (.RoleARN // .role_arn)
        | select(. != null and . != "")
    ' | head -n1)

    if [ -n "$linked_arn" ]; then
        log_success "ocm-role を作成・リンクしました: ${linked_arn}"
        return 0
    fi

    unlinked_arn=$(echo "$roles" | jq -r '
        .[]
        | (.RoleARN // .role_arn)
        | select(. != null and . != "")
    ' | head -n1)

    if [ -n "$unlinked_arn" ]; then
        log_warning "作成後も未リンクのため link を実行します: ${unlinked_arn}"
        if rosa link ocm-role --role-arn "${unlinked_arn}" --yes; then
            log_success "ocm-role をリンクしました: ${unlinked_arn}"
            return 0
        fi
    fi

    log_error "ocm-role の作成後もリンク状態を確認できません"
    log_info "確認: rosa list ocm-roles"
    return 1
}

remove_ocm_role() {
    local aws_account
    local roles
    local remaining
    local role_arn
    local role_obj
    local i
    local count

    log_info "ocm-role の削除確認中（アカウントクリーンアップ）..."

    if [ "${KEEP_OCM_ROLE:-false}" = "true" ]; then
        log_info "KEEP_OCM_ROLE=true のため ocm-role 削除をスキップします"
        return 0
    fi

    _ocm_role_require_tools || return 1

    aws_account=$(_ocm_role_aws_account) || {
        log_error "AWS アカウント ID を取得できません"
        return 1
    }

    remaining=$(_ocm_role_remaining_clusters "$aws_account")
    if [ "${remaining:-0}" -gt 0 ]; then
        log_warning "同一 AWS アカウントに ROSA クラスターが ${remaining} 件残っているため ocm-role は削除しません"
        log_info "全クラスター削除後に再実行するか、手動で: rosa unlink / rosa delete ocm-role"
        return 0
    fi

    roles=$(_ocm_role_list_for_account "$aws_account")
    count=$(echo "$roles" | jq 'length')
    if [ "${count:-0}" -eq 0 ]; then
        log_success "削除対象の ocm-role はありません（既にクリーン）"
        return 0
    fi

    for i in $(seq 0 $((count - 1))); do
        role_obj=$(echo "$roles" | jq -c ".[$i]")
        role_arn=$(_ocm_role_arn_of "$role_obj")
        if [ -z "$role_arn" ]; then
            continue
        fi

        if _ocm_role_is_linked "$role_obj"; then
            log_info "ocm-role を unlink します: ${role_arn}"
            if ! rosa unlink ocm-role --role-arn "${role_arn}" --yes; then
                log_error "ocm-role の unlink に失敗しました（Org Admin 権限が必要な場合があります）"
                return 1
            fi
        fi

        log_info "ocm-role を削除します: ${role_arn}"
        if ! rosa delete ocm-role --role-arn "${role_arn}" --mode auto --yes; then
            log_error "ocm-role の削除に失敗しました: ${role_arn}"
            return 1
        fi
        log_success "ocm-role を削除しました: ${role_arn}"
    done

    return 0
}

# 直接実行されたとき
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    set -euo pipefail
    case "${1:-}" in
        ensure) ensure_ocm_role ;;
        remove) remove_ocm_role ;;
        *)
            echo "Usage: $0 {ensure|remove}" >&2
            exit 1
            ;;
    esac
fi
