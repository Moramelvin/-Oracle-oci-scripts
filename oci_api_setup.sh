#!/usr/bin/env bash
set -euo pipefail

# ================= 可自定义配置 =================
GROUP_NAME="Group_for_Api_used"
USER_NAME="User_for_Api_used"
POLICY_NAME="Policy_for_Api_used"
KEY_DIR="$HOME/.oci_api_keys"
# ===============================================

# 1. 环境检查（确保在 OCI Cloud Shell 中运行）
if ! command -v oci >/dev/null 2>&1; then
    echo "[错误] 未检测到 oci CLI，请在甲骨文云控制台的 Cloud Shell 中运行此脚本。"
    exit 1
fi

TENANCY_OCID="${OCI_TENANCY:-}"
REGION="${OCI_REGION:-}"

if [[ -z "$TENANCY_OCID" ]]; then
    echo "[错误] 未获取到 OCI_TENANCY 环境变量，请确认当前处于 OCI Cloud Shell 环境。"
    exit 1
fi

echo "检测到租户 OCID: $TENANCY_OCID"
echo "当前区域: ${REGION:-未知}"
echo "----------------------------------------"

# 2. 询问是否附加只读监控/账单权限（默认拒绝）
read -r -p "是否允许该 API 查看实时流量监控 (metrics)？[y/N]: " ALLOW_METRICS
read -r -p "是否允许该 API 查看月度总流量与费用报表 (usage-reports)？[y/N]: " ALLOW_USAGE

# 3. 创建用户组、用户并绑定关系
echo "[1/5] 正在创建用户组: $GROUP_NAME ..."
GROUP_ID=$(oci iam group create \
    --compartment-id "$TENANCY_OCID" \
    --name "$GROUP_NAME" \
    --description "Restricted API group created by self-hosted script" \
    --query 'data.id' --raw-output)

echo "[2/5] 正在创建 API 用户: $USER_NAME ..."
USER_ID=$(oci iam user create \
    --compartment-id "$TENANCY_OCID" \
    --name "$USER_NAME" \
    --description "Restricted API user created by self-hosted script" \
    --query 'data.id' --raw-output)

echo "[3/5] 正在将用户加入用户组 ..."
oci iam group add-user \
    --group-id "$GROUP_ID" \
    --user-id "$USER_ID" >/dev/null

# 4. 组装并创建最小权限策略
# 注：如果账号是非常早期的非 Identity Domain 架构，可将下方 'Default'/ 去掉
STATEMENTS=(
    "\"Allow group 'Default'/'${GROUP_NAME}' to manage instance-family in tenancy\""
    "\"Allow group 'Default'/'${GROUP_NAME}' to manage volume-family in tenancy\""
    "\"Allow group 'Default'/'${GROUP_NAME}' to manage virtual-network-family in tenancy\""
)

if [[ "${ALLOW_METRICS,,}" == "y" ]]; then
    STATEMENTS+=("\"Allow group 'Default'/'${GROUP_NAME}' to read metrics in tenancy\"")
fi

if [[ "${ALLOW_USAGE,,}" == "y" ]]; then
    STATEMENTS+=("\"Allow group 'Default'/'${GROUP_NAME}' to read usage-reports in tenancy\"")
fi

IFS=,
STATEMENTS_JSON="[${STATEMENTS[*]}]"
unset IFS

echo "[4/5] 正在创建安全策略: $POLICY_NAME ..."
oci iam policy create \
    --compartment-id "$TENANCY_OCID" \
    --name "$POLICY_NAME" \
    --description "Least-privilege policy for API user" \
    --statements "$STATEMENTS_JSON" >/dev/null

# 5. 本地生成 RSA 密钥对并上传公钥
echo "[5/5] 正在生成 API 密钥对并上传公钥 ..."
mkdir -p "$KEY_DIR"
chmod 700 "$KEY_DIR"

KEY_FILE="${KEY_DIR}/${USER_NAME}_private.pem"
PUB_FILE="${KEY_DIR}/${USER_NAME}_public.pem"

openssl genrsa -out "$KEY_FILE" 2048 2>/dev/null
chmod 600 "$KEY_FILE"
openssl rsa -pubout -in "$KEY_FILE" -out "$PUB_FILE" 2>/dev/null

FINGERPRINT=$(oci iam user api-key upload \
    --user-id "$USER_ID" \
    --key-file "$PUB_FILE" \
    --query 'data.fingerprint' --raw-output)

# 6. 输出配置信息
echo ""
echo "================ 创建完成 ================"
echo "请将以下配置填入你的工具或 ~/.oci/config："
echo ""
echo "[DEFAULT]"
echo "user=${USER_ID}"
echo "fingerprint=${FINGERPRINT}"
echo "tenancy=${TENANCY_OCID}"
echo "region=${REGION}"
echo "key_file=${KEY_FILE}"
echo ""
echo "私钥路径: ${KEY_FILE} (请妥善保存，切勿泄露给他人)"
echo "=========================================="
