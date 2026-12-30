#!/bin/sh
# oci-storage.sh — 在 Oracle Cloud Shell 里创建对象存储桶，放一个文本文件
#
# Cloud Shell 已预装 oci CLI 并以当前用户身份登录，无需 API 密钥配置。
# 脚本自动完成：查租户/区域/命名空间 → 创建公有桶（已存在则复用并
# 改为公有）→ 生成文本文件（内容：区域名、创建时间）→ 上传 → 输出
# 公开 URL，可直接 curl 访问，并当场 curl 验证一遍。
#
# 用法：
#   sh oci-storage.sh              # 确认后创建
#   sh oci-storage.sh --yes        # 跳过确认
#   sh oci-storage.sh --dry-run    # 只查不建，看预选结果
#
# 可调环境变量：
#   BUCKET     桶名，默认 bucket-年月日-时分秒（控制台式命名）
#   OBJECT     对象名（文件名），默认时间戳.txt（如 20261230-175332.txt）
#   PUBLIC_ACCESS  公开方式，默认 ObjectReadWithoutList（知道文件名就能
#                  读，但不能列桶里有什么）；ObjectRead 还能列目录；
#                  NoPublicAccess 私有
#   COMPARTMENT_ID  区间 OCID，默认租户根区间
#
# 注意：
# - Always Free 对象存储额度 20GB + 5 万次 API 请求/月，只在主区域免费；
#   脚本检测到当前区域不是主区域会警告。
# - 桶是公有的：任何人知道 URL 就能读里面的文件，不要放敏感内容。

set -u

if [ -t 1 ] || [ -t 2 ]; then
  C_BLUE=$(printf '\033[34m'); C_RED=$(printf '\033[31m')
  C_GREEN=$(printf '\033[32m'); C_RESET=$(printf '\033[0m')
else
  C_BLUE=""; C_RED=""; C_GREEN=""; C_RESET=""
fi
blue()  { printf '%b%s%b' "$C_BLUE" "$1" "$C_RESET"; }
red()   { printf '%b%s%b\n' "$C_RED" "$1" "$C_RESET"; }
green() { printf '%b%s%b\n' "$C_GREEN" "$1" "$C_RESET"; }

YES=0; DRY_RUN=0
for arg in "$@"; do
  case "$arg" in
    --yes) YES=1 ;;
    --dry-run) DRY_RUN=1 ;;
    *) red "未知参数: $arg（支持 --yes / --dry-run）" >&2; exit 1 ;;
  esac
done

command -v oci >/dev/null 2>&1 || { red "找不到 oci 命令，请在 Oracle Cloud Shell 里运行" >&2; exit 1; }

# 租户：Cloud Shell 环境变量优先，其次 ~/.oci/config
TENANCY=${OCI_TENANCY:-}
if [ -z "$TENANCY" ] && [ -f "$HOME/.oci/config" ]; then
  TENANCY=$(sed -n 's/^tenancy[[:space:]]*=[[:space:]]*//p' "$HOME/.oci/config" | head -1)
fi
[ -n "$TENANCY" ] || { red "拿不到租户 OCID（OCI_TENANCY 为空且 ~/.oci/config 里没有）" >&2; exit 1; }
COMPARTMENT=${COMPARTMENT_ID:-$TENANCY}
REGION=${OCI_REGION:-}
if [ -z "$REGION" ] && [ -f "$HOME/.oci/config" ]; then
  REGION=$(sed -n 's/^region[[:space:]]*=[[:space:]]*//p' "$HOME/.oci/config" | head -1)
fi
[ -n "$REGION" ] || REGION="(oci CLI 默认)"

HOME_REGION=$(oci iam region-subscription list --tenancy-id "$TENANCY" \
  --query 'data[?"is-home-region"]."region-name" | [0]' --raw-output 2>/dev/null || echo "")

NAMESPACE=$(oci os ns get --query data --raw-output 2>/dev/null || echo "")
[ -n "$NAMESPACE" ] || { red "拿不到对象存储命名空间（oci os ns get 失败）" >&2; exit 1; }

NOW=$(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S')
BUCKET=${BUCKET:-"bucket-$(date '+%Y%m%d-%H%M%S')"}
OBJECT=${OBJECT:-"$(TZ=Asia/Shanghai date '+%Y%m%d-%H%M%S').txt"}
PUBLIC_ACCESS=${PUBLIC_ACCESS:-ObjectReadWithoutList}
case "$PUBLIC_ACCESS" in
  ObjectReadWithoutList|ObjectRead|NoPublicAccess) ;;
  *) red "PUBLIC_ACCESS 只能是 ObjectReadWithoutList / ObjectRead / NoPublicAccess，收到: $PUBLIC_ACCESS" >&2; exit 1 ;;
esac

# 桶是否已存在（存在就复用，不重复创建）
if oci os bucket get --bucket-name "$BUCKET" >/dev/null 2>&1; then
  BUCKET_STATE="已存在，复用"
else
  BUCKET_STATE="新建"
fi

echo "预选结果："
echo "  区域:     $(blue "$REGION")${HOME_REGION:+（主区域 $HOME_REGION）}"
echo "  命名空间: $NAMESPACE"
echo "  桶:       $BUCKET（$BUCKET_STATE，公有 $PUBLIC_ACCESS）"
echo "  文件:     $OBJECT"
echo "  文件内容: 区域名 + 创建时间（$NOW 北京时间）"
echo "  访问方式: 公开 URL，curl 直接读（免登录）"
if [ -n "$HOME_REGION" ] && [ -n "${OCI_REGION:-}" ] && [ "$OCI_REGION" != "$HOME_REGION" ]; then
  red "  警告: 当前区域不是主区域，Always Free 对象存储额度只在主区域免费，非主区域可能收费。"
fi

if [ "$DRY_RUN" = 1 ]; then
  echo "--dry-run：只查不建，到此结束。"
  exit 0
fi

if [ "$YES" != 1 ]; then
  printf '按上面创建？[y/N] '
  read -r ans
  case "$ans" in
    y|Y|yes|YES) ;;
    *) echo "已取消。"; exit 0 ;;
  esac
fi

# 1. 创建桶（已存在跳过）
if [ "$BUCKET_STATE" = "新建" ]; then
  echo "创建桶 $BUCKET ..."
  if ! oci os bucket create --compartment-id "$COMPARTMENT" --name "$BUCKET" \
       --public-access-type "$PUBLIC_ACCESS" >/dev/null; then
    red "创建桶失败，错误见上方 oci 输出。" >&2; exit 1
  fi
  green "桶创建成功。"
else
  echo "桶 $BUCKET 已存在，复用，改为公有（$PUBLIC_ACCESS）..."
  if ! oci os bucket update --bucket-name "$BUCKET" \
       --public-access-type "$PUBLIC_ACCESS" >/dev/null; then
    red "改桶为公有失败，错误见上方 oci 输出。" >&2; exit 1
  fi
fi

# 2. 生成文本文件并上传（内容：区域名、创建时间）
TMP_FILE=$(mktemp)
trap 'rm -f "$TMP_FILE"' EXIT INT TERM
{
  echo "区域名: $REGION"
  echo "创建时间: $NOW (Asia/Shanghai)"
} > "$TMP_FILE"

echo "上传 $OBJECT ..."
if ! oci os object put --bucket-name "$BUCKET" --name "$OBJECT" \
     --file "$TMP_FILE" --content-type "text/plain; charset=utf-8" \
     --force >/dev/null; then
  red "上传失败，错误见上方 oci 输出。" >&2; exit 1
fi
green "上传成功。"

# 3. 公开 URL + 当场 curl 验证
OBJECT_URL_PATH=$(printf '%s' "$OBJECT" | sed 's/ /%20/g')
PUBLIC_URL="https://objectstorage.$REGION.oraclecloud.com/n/$NAMESPACE/b/$BUCKET/o/$OBJECT_URL_PATH"

echo ""
green "完成。文本内容："
sed 's/^/  /' "$TMP_FILE"
echo ""
echo "怎么访问这个文本的内容（公有桶，免登录）："
echo ""
echo "  curl \"$(blue "$PUBLIC_URL")\""
echo ""
echo "浏览器直接打开这个 URL 也可以。"
echo ""
echo "当场验证（curl 读一遍）："
if curl -fsS "$PUBLIC_URL"; then
  green "验证成功，公开访问正常。"
else
  red "curl 验证失败：桶刚改公有可能还没生效，等一分钟再 curl 上面的 URL 试试。"
fi
echo ""
echo "提醒：桶是公有的，任何人知道 URL 就能读，不要往里面放敏感文件。"
