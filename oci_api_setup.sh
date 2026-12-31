#!/usr/bin/env bash
set -euo pipefail

# ================= 可自定义配置 =================
GROUP_NAME="Group_for_Api_used"
USER_NAME="User_for_Api_used"
POLICY_NAME="Policy_for_Api_used"
# ===============================================

# 1. 环境检查（确保在 OCI Cloud Shell 中运行）
for cmd in oci python3; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "[错误] 未检测到 ${cmd}，请在甲骨文云控制台的 Cloud Shell 中运行此脚本。"
        exit 1
    fi
done

TENANCY_OCID="${OCI_TENANCY:-}"
REGION="${OCI_REGION:-}"

if [[ -z "$TENANCY_OCID" ]]; then
    echo "[错误] 未获取到 OCI_TENANCY 环境变量，请确认当前处于 OCI Cloud Shell 环境。"
    exit 1
fi

# ================= 辅助函数 =================
parse_first_id() {
    python3 -c '
import json, sys
raw = sys.stdin.read().strip()
if not raw:
    sys.exit(0)
data = json.loads(raw).get("data") or []
for item in data:
    if item.get("lifecycle-state", "ACTIVE") != "DELETED":
        print(item.get("id", ""))
        break
'
}

parse_field_list() {
    local field="$1"
    python3 -c '
import json, sys
field = sys.argv[1]
raw = sys.stdin.read().strip()
if not raw:
    sys.exit(0)
data = json.loads(raw).get("data") or []
for item in data:
    if item.get("lifecycle-state", "ACTIVE") != "DELETED":
        val = item.get(field)
        if val:
            print(val)
' "$field"
}

get_group_id() {
    local raw
    raw=$(oci iam group list --compartment-id "$TENANCY_OCID" --name "$GROUP_NAME" --output json)
    printf '%s' "$raw" | parse_first_id
}

get_user_id() {
    local raw
    raw=$(oci iam user list --compartment-id "$TENANCY_OCID" --name "$USER_NAME" --output json)
    printf '%s' "$raw" | parse_first_id
}

get_policy_id() {
    local raw
    raw=$(oci iam policy list --compartment-id "$TENANCY_OCID" --name "$POLICY_NAME" --output json)
    printf '%s' "$raw" | parse_first_id
}

status_text() {
    if [[ -n "$1" ]]; then
        echo "已存在"
    else
        echo "不存在"
    fi
}
# ============================================

echo "检测到租户 OCID: $TENANCY_OCID"
echo "当前区域: ${REGION:-未知}"
echo "----------------------------------------"
echo "正在检测是否已存在同名对象..."

EXISTING_GROUP_ID="$(get_group_id)"
EXISTING_USER_ID="$(get_user_id)"
EXISTING_POLICY_ID="$(get_policy_id)"

GROUP_ID="$EXISTING_GROUP_ID"
USER_ID="$EXISTING_USER_ID"
POLICY_ID="$EXISTING_POLICY_ID"
CREATED_ANY=0

# 2. 如果检测到任意同名对象，询问处理方式
if [[ -n "$EXISTING_GROUP_ID" || -n "$EXISTING_USER_ID" || -n "$EXISTING_POLICY_ID" ]]; then
    echo ""
    echo "[提示] 检测到当前租户中已存在以下同名对象："
    echo "  - 用户组 (${GROUP_NAME}): $(status_text "$EXISTING_GROUP_ID")"
    echo "  - 账户 (${USER_NAME}): $(status_text "$EXISTING_USER_ID")"
    echo "  - 策略 (${POLICY_NAME}): $(status_text "$EXISTING_POLICY_ID")"
    echo ""
    echo "请选择处理方式："
    echo "  [1] 跳过已有对象，仅补建缺失项（保留旧对象和现有手动 API 密钥，不删除）"
    echo "  [2] 删除上述旧对象并全新重建（该账户下已有的 API 密钥会一并删除并失效）"
    echo "  [3] 取消并退出（默认）"
    echo ""
    read -r -p "请输入选项 [1/2/3]（默认 3）: " ACTION
    ACTION="${ACTION:-3}"

    case "$ACTION" in
        1)
            echo "[操作] 已选择跳过已有对象，仅补建缺失项。"
            ;;
        2)
            echo ""
            read -r -p "确认删除上述所有同名对象（含旧账户下的 API 密钥）并重新创建？[y/N]: " CONFIRM_DEL
            if [[ "${CONFIRM_DEL,,}" != "y" ]]; then
                echo "[取消] 已取消操作，未做任何修改。"
                exit 0
            fi

            # 安全预检：若旧用户组中存在其他用户，立刻中止
            if [[ -n "$EXISTING_GROUP_ID" ]]; then
                RAW_GROUP_MEM=$(oci iam user-group-membership list \
                    --compartment-id "$TENANCY_OCID" \
                    --group-id "$EXISTING_GROUP_ID" \
                    --all --output json)
                mapfile -t GROUP_MEMBER_UIDS < <(printf '%s' "$RAW_GROUP_MEM" | parse_field_list "user-id")
                if (( ${#GROUP_MEMBER_UIDS[@]} > 0 )); then
                    for muid in "${GROUP_MEMBER_UIDS[@]}"; do
                        if [[ -n "$muid" && "$muid" != "$EXISTING_USER_ID" ]]; then
                            echo "[中止] 用户组 ${GROUP_NAME} 中仍包含其他用户 (${muid})。"
                            echo "       为避免影响其他账号权限，本次未做任何删除操作。"
                            exit 1
                        fi
                    done
                fi
            fi

            echo ""
            echo "正在清理旧的同名对象..."

            # 2.1 删除旧策略
            if [[ -n "$EXISTING_POLICY_ID" ]]; then
                echo "  - 删除旧策略: $POLICY_NAME ..."
                oci iam policy delete --policy-id "$EXISTING_POLICY_ID" --force >/dev/null
            fi

            # 2.2 清理旧账户下已绑定的 API 密钥、组关系并删除旧账户
            if [[ -n "$EXISTING_USER_ID" ]]; then
                RAW_KEYS=$(oci iam user api-key list --user-id "$EXISTING_USER_ID" --output json)
                mapfile -t API_FPS < <(printf '%s' "$RAW_KEYS" | parse_field_list "fingerprint")
                if (( ${#API_FPS[@]} > 0 )); then
                    for fp in "${API_FPS[@]}"; do
                        echo "  - 删除旧账户绑定的 API 密钥: $fp ..."
                        oci iam user api-key delete --user-id "$EXISTING_USER_ID" --fingerprint "$fp" --force >/dev/null
                    done
                fi

                RAW_USER_MEM=$(oci iam user-group-membership list \
                    --compartment-id "$TENANCY_OCID" \
                    --user-id "$EXISTING_USER_ID" \
                    --all --output json)
                mapfile -t USER_MEM_IDS < <(printf '%s' "$RAW_USER_MEM" | parse_field_list "id")
                if (( ${#USER_MEM_IDS[@]} > 0 )); then
                    for mid in "${USER_MEM_IDS[@]}"; do
                        echo "  - 解除账户与用户组的绑定: $mid ..."
                        oci iam user-group-membership delete --user-group-membership-id "$mid" --force >/dev/null
                    done
                fi

                echo "  - 删除旧账户: $USER_NAME ..."
                oci iam user delete --user-id "$EXISTING_USER_ID" --force >/dev/null
            fi

            # 2.3 删除旧用户组（重试数次以应对云端短暂同步延迟）
            if [[ -n "$EXISTING_GROUP_ID" ]]; then
                echo "  - 删除旧用户组: $GROUP_NAME ..."
                GROUP_DELETED=0
                for _ in $(seq 1 6); do
                    if oci iam group delete --group-id "$EXISTING_GROUP_ID" --force >/dev/null 2>&1; then
                        GROUP_DELETED=1
                        break
                    fi
                    if [[ -z "$(get_group_id)" ]]; then
                        GROUP_DELETED=1
                        break
                    fi
                    sleep 2
                done
                if [[ "$GROUP_DELETED" -ne 1 ]]; then
                    echo "[错误] 删除用户组 ${GROUP_NAME} 失败（可能云端仍在同步成员移除），请稍等片刻后重试，或到控制台手动删除。"
                    exit 1
                fi
            fi

            # 2.4 等待云端删除完全生效
            echo "  - 等待云端同步删除结果..."
            SYNC_OK=0
            for _ in $(seq 1 15); do
                if [[ -z "$(get_group_id)" && -z "$(get_user_id)" && -z "$(get_policy_id)" ]]; then
                    SYNC_OK=1
                    break
                fi
                sleep 2
            done
            if [[ "$SYNC_OK" -ne 1 ]]; then
                echo "[警告] 旧对象删除后同步较慢（超过 30 秒），请稍等约一分钟后再重新运行此脚本。"
                exit 1
            fi

            echo "[成功] 旧的同名对象已全部清理，开始重新创建..."
            echo ""
            GROUP_ID=""
            USER_ID=""
            POLICY_ID=""
            ;;
        3|*)
            echo "[取消] 已取消操作，未做任何修改。"
            exit 0
            ;;
    esac
else
    echo "未检测到同名对象，准备开始全新创建。"
fi

# 3. 仅在需要新建策略时，询问是否附加只读监控/账单权限（默认拒绝）
ALLOW_METRICS="n"
ALLOW_USAGE="n"
if [[ -z "$POLICY_ID" ]]; then
    echo "----------------------------------------"
    read -r -p "是否允许该账户查看实时流量监控 (metrics)？[y/N]: " ALLOW_METRICS
    read -r -p "是否允许该账户查看月度总流量与费用报表 (usage-reports)？[y/N]: " ALLOW_USAGE
fi

echo "----------------------------------------"

# 4. 创建或复用用户组
if [[ -z "$GROUP_ID" ]]; then
    echo "[1/4] 正在创建用户组: $GROUP_NAME ..."
    GROUP_ID=$(oci iam group create \
        --compartment-id "$TENANCY_OCID" \
        --name "$GROUP_NAME" \
        --description "Restricted API group created by self-hosted script" \
        --query 'data.id' --raw-output)
    CREATED_ANY=1
else
    echo "[1/4] [跳过] 用户组 $GROUP_NAME 已存在。"
fi

# 5. 创建或复用账户
if [[ -z "$USER_ID" ]]; then
    echo "[2/4] 正在创建受限账户: $USER_NAME ..."
    USER_ID=$(oci iam user create \
        --compartment-id "$TENANCY_OCID" \
        --name "$USER_NAME" \
        --description "Restricted API user created by self-hosted script" \
        --query 'data.id' --raw-output)
    CREATED_ANY=1
else
    echo "[2/4] [跳过] 账户 $USER_NAME 已存在。"
fi

# 6. 确认并绑定账户与用户组关系
RAW_CHECK_MEM=$(oci iam user-group-membership list \
    --compartment-id "$TENANCY_OCID" \
    --group-id "$GROUP_ID" \
    --user-id "$USER_ID" \
    --output json)
MEM_EXISTS=$(printf '%s' "$RAW_CHECK_MEM" | parse_first_id)

if [[ -z "$MEM_EXISTS" ]]; then
    echo "[3/4] 正在将账户加入用户组 ..."
    oci iam group add-user \
        --group-id "$GROUP_ID" \
        --user-id "$USER_ID" >/dev/null
    CREATED_ANY=1
else
    echo "[3/4] [跳过] 账户已在用户组 $GROUP_NAME 中。"
fi

# 7. 创建或保留最小权限策略
# 注：如果账号是非常早期的非 Identity Domain 架构，可将下方 'Default'/ 去掉
if [[ -z "$POLICY_ID" ]]; then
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

    echo "[4/4] 正在创建安全策略: $POLICY_NAME ..."
    POLICY_ID=$(oci iam policy create \
        --compartment-id "$TENANCY_OCID" \
        --name "$POLICY_NAME" \
        --description "Least-privilege policy for API user" \
        --statements "$STATEMENTS_JSON" \
        --query 'data.id' --raw-output)
    CREATED_ANY=1
else
    echo "[4/4] [跳过] 策略 $POLICY_NAME 已存在，保留原权限未改动。"
fi

# 8. 输出结果与手动创建 API 密钥指引（不生成本地密钥）
echo ""
if [[ "$CREATED_ANY" -eq 1 ]]; then
    echo "================ 创建完成 ================"
else
    echo "================ 处理完成 ================"
fi
echo "本次未自动生成或上传 API 密钥，也未在本地写入任何私钥文件。"
echo ""
echo "租户 OCID:  ${TENANCY_OCID}"
echo "当前区域:   ${REGION:-未知}"
echo "用户组:     ${GROUP_NAME} (${GROUP_ID})"
echo "受限账户:   ${USER_NAME} (${USER_ID})"
echo "安全策略:   ${POLICY_NAME} (${POLICY_ID})"
echo ""
echo "下一步（在 OCI 控制台手动生成 API 密钥）："
echo "  1. 打开 身份与安全 (Identity & Security) -> 域 (Domains) -> Default -> 用户 (Users)"
echo "  2. 点击账户 ${USER_NAME}"
echo "  3. 在页面左下角或选项卡中找到 API 密钥 (API keys) -> 添加 API 密钥 (Add API key)"
echo "  4. 选择 生成 API 密钥对 (Generate API key pair)，下载私钥并保存，再点击 添加 (Add)"
echo "  5. 复制弹出的配置文件预览内容（含 user/fingerprint/tenancy/region）到你的工具中"
echo "=========================================="
