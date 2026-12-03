# Profiles

環境プロファイルの一覧と、各プロファイル固有の手順。

## プロファイル一覧

| プロファイル | 用途 | 主要コンポーネント |
|-------------|------|-------------------|
| `mta-full.env` | MTA ワークショップ（フル） | MTA Operator, Tackle |
| `mta-light.env` | MTA ワークショップ（軽量） | MTA Operator |
| `openshift-ai.env` | OpenShift AI 検証 | RHOAI, GPU Operator, NFD |
| `ai-serving.env` | AI モデルサービング | RHOAI, GPU, KServe |
| `observability.env` | 可観測性デモ | Logging, Monitoring |
| `mce-odf.env` | MCE + ODF + HCP | Multicluster Engine, ODF, Hosted Control Planes |
| `external-oauth.env` | External Auth 検証 | Keycloak（外部 OIDC）, break-glass credential |
| `custom-example.env` | テンプレート | カスタマイズ用 |

## 使い方

```bash
# プロファイルを指定してデプロイ
export PROFILE=mce-odf
./deploy.sh

# 削除
export PROFILE=mce-odf
./destroy.sh
```

---

## mce-odf プロファイル: HCP クラスター作成手順

`mce-odf` プロファイルでは、ROSA 上に MCE + ODF を構築し、
さらに Hosted Control Plane (HCP) で Self-Managed の OCP クラスターを作成できます。

### 前提条件

- ROSA クラスターに MCE operator がインストール済み（`hypershift` / `hypershift-local-hosting` 有効）
- `oc` CLI でホスティングクラスターにログイン済み
- `env.sh` に AWS 認証情報が設定済み
- Pull Secret を配置済み

### 1. hcp CLI のインストール

MCE がインストールされると `ConsoleCLIDownload` リソースからダウンロードできます。

```bash
# ダウンロード URL を取得
oc get ConsoleCLIDownload hcp-cli-download -o jsonpath='{.spec.links[0].href}'

# ダウンロード＆配置 (macOS ARM の例)
curl -ko hcp.tar.gz https://hcp-cli-download-multicluster-engine.apps.<cluster-domain>/darwin/arm64/hcp.tar.gz
tar xfz hcp.tar.gz
sudo mv hcp /usr/local/bin/
```

### 2. Pull Secret の配置

https://console.redhat.com/openshift/install/pull-secret からダウンロード：

```bash
cp ~/Downloads/pull-secret.txt ./pull-secret.txt
```

### 3. 環境変数の設定

```bash
export HCP_CLUSTER_NAME="my-hosted"
export HCP_BASE_DOMAIN="sandbox1863.opentlc.com"
```

> **Tip**: `HCP_BASE_DOMAIN` には Red Hat Demo Platform の `aws_route53_domain` を利用すると
> DNS 委任が不要で扱いやすい。

オプション変数：

| 変数 | デフォルト | 説明 |
|------|-----------|------|
| `HCP_REGION` | env.sh の `AWS_DEFAULT_REGION` | AWS リージョン |
| `HCP_NODE_REPLICAS` | 2 | Worker ノード数 |
| `HCP_RELEASE_IMAGE` | 最新 | OCP リリースイメージ |
| `HCP_PULL_SECRET` | `./pull-secret.txt` | Pull Secret パス |
| `HCP_NAMESPACE` | `clusters` | HostedCluster の namespace |

### 4. AWS リソース事前準備

```bash
./scripts/hcp-create-cluster.sh prepare
```

以下を作成します：
- S3 バケット（OIDC 用）
- IAM ロール
- STS credentials ファイル
- クラスター上に OIDC Secret

### 5. Hosted Cluster 作成

```bash
./scripts/hcp-create-cluster.sh create
```

### 6. 状態確認

```bash
./scripts/hcp-create-cluster.sh status

# 詳細
oc -n clusters get hostedcluster -w
oc -n clusters get nodepool -w
```

### 7. Hosted Cluster へのアクセス

```bash
# kubeconfig 取得
oc extract secret/${HCP_CLUSTER_NAME}-admin-kubeconfig -n clusters --to=- > my-hosted.kubeconfig

# 接続確認
oc --kubeconfig=my-hosted.kubeconfig get nodes
oc --kubeconfig=my-hosted.kubeconfig get co
```

### 8. 削除

```bash
./scripts/hcp-create-cluster.sh destroy
```

クラスター、AWS インフラ（VPC、IAM ロール等）、S3 バケットをすべてクリーンアップします。

### クイックリファレンス

```bash
# 全体フロー
export HCP_CLUSTER_NAME="my-hosted"
export HCP_BASE_DOMAIN="sandbox1863.opentlc.com"

./scripts/hcp-create-cluster.sh prepare   # AWS リソース準備
./scripts/hcp-create-cluster.sh create    # クラスター作成
./scripts/hcp-create-cluster.sh status    # 状態確認
./scripts/hcp-create-cluster.sh destroy   # 削除
```

---

## external-oauth プロファイル: Keycloak による External Authentication

ROSA HCP の組み込み OAuth サーバーを使わず、Keycloak を External OIDC Provider として
kube-apiserver / Console が直接トークンを検証する構成。

### 構成

```
deploy.sh
 ├─ Terraform: ROSA HCP (external_auth_providers_enabled = true)
 │              ※ htpasswd IDP / admin ユーザーは作成しない
 ├─ scripts/external-auth.sh: rosa create break-glass-credential → .rosa-demo/<cluster>-break-glass.kubeconfig
 └─ Ansible (KUBECONFIG = break-glass)
     ├─ gitops        : ArgoCD → gitops/environments/external-oauth/apps
     │                   ├─ keycloak            (Deployment / Service / Route)
     │                   └─ external-auth-rbac  (Group cluster-admins → ClusterRole cluster-admin)
     └─ external_auth : setup_external_auth.yml
                         ├─ realm "openshift" 生成（users / groups / clients）→ Secret
                         ├─ rosa create external-auth-provider（Issuer = Keycloak Route）
                         └─ ID トークンで kube-apiserver 認証・RBAC を自動検証
```

| 項目 | 値 |
|------|-----|
| Issuer URL | `https://<keycloak route>/realms/openshift` |
| username claim | `preferred_username`（prefixPolicy `NoPrefix` → ユーザー名は `cluster-admin` / `user1`。rosa CLI では指定できないため OCM API で provider を作成） |
| groups claim | `groups`（Keycloak グループ名、フルパスなし） |
| audiences | `openshift-console`, `openshift-cli` |
| Console クライアント | `openshift-console`（confidential, redirect `<console>/auth/callback`） |
| CLI クライアント | `openshift-cli`（public, redirect `http://localhost:8080/*`） |

| ユーザー | Keycloak グループ | 権限 |
|---------|------------------|------|
| `cluster-admin` | `cluster-admins` | ClusterRole `cluster-admin` |
| `user1`..`userN`（N = `TF_VAR_workshop_user_count`） | `workshop-users` | 既定（self-provisioner でプロジェクト作成可） |

### 前提

- `env.sh` に `EXTERNAL_AUTH_ADMIN_PASSWORD` / `EXTERNAL_AUTH_USER_PASSWORD` を設定
  （未設定時は `TF_VAR_cluster_admin_password` / `TF_VAR_workshop_user_password`。cluster-admin に `TF_VAR_admin_password` は使わない）
- `gitops/environments/external-oauth/` を GitHub の `main` に push 済み（ArgoCD が参照）
- `CLUSTER_VIA=terraform`（rosa-cli 方式は Ansible が動かないため未対応）

### デプロイ

```bash
export PROFILE=external-oauth
./deploy.sh
```

### ログイン

```bash
# Console: ブラウザで Console URL → Keycloak ログイン画面

# CLI（oc-oidc プラグイン、ブラウザが開く）
./scripts/external-auth.sh login-help

# 緊急用（Keycloak 停止時など）: break-glass kubeconfig（有効期限 BREAK_GLASS_EXPIRATION, 最大 24h）
eval "$(./scripts/external-auth.sh kubeconfig | tail -1)"

# ユーザー名・パスワード・URL の表示（env.sh を読み込んでから）
source ./env.sh && ./scripts/external-auth.sh credentials

# 状態確認
./scripts/external-auth.sh status
```

### 制約・注意

- External Auth は **クラスター作成時のみ** 有効化できる（既存クラスターを切り替え不可）
- External auth provider は編集不可。Issuer 変更時は `rosa delete external-auth-provider` 後に再実行
- Keycloak は同一クラスター上で動作するため、Keycloak 停止中は通常ユーザーはログインできない（break-glass で復旧）
- Keycloak は `start-dev`（組み込み H2）。Pod 再起動で realm は Secret の内容に戻る（検証用途向け）
- 組み込み OAuth 前提の機能（Console の "Copy login command"、OpenShift OAuth を使う ArgoCD SSO 等）は利用不可
- `openshift-cli` クライアントは自動検証のため password grant を有効化している（検証環境向け設定）
