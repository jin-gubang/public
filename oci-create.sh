#!/bin/sh
# oci-create.sh — 在 Oracle Cloud Shell 里一键创建实例
#
# Cloud Shell 已预装 oci CLI 并以当前用户身份登录，无需 API 密钥配置。
# 脚本自动完成：查租户/区域/可用域 → 选最新镜像 → 复用或新建网络
# (VCN+IGW+路由+安全列表+公网子网) → 复用或新生成 SSH 密钥 → 创建 →
# 等 RUNNING → 输出公网 IP 和 SSH 命令。
#
# 用法：
#   sh oci-create.sh                 # 默认 ARM 2C12G，Ubuntu 24.04，确认后创建
#   sh oci-create.sh --yes           # 跳过确认
#   sh oci-create.sh --dry-run       # 只查不建，看预选结果
#   sh oci-create.sh --grab          # 没货时轮询所有 AD 重试（默认 60 秒一轮）
#   sh oci-create.sh --tries 10      # 没货时循环尝试 10 轮，每轮间隔 60 秒（默认 1 轮）
#   SHAPE=amd sh oci-create.sh       # AMD Micro 免费机
#   OCPUS=4 MEMORY=24 sh oci-create.sh   # ARM 4C24G（PAYG 免费额度，免费号会超额）
#
# 可调环境变量：
#   NAME         实例名，默认不填，用 Oracle 默认名（instanceYYYYMMDDhhmmss）
#   SHAPE        arm（默认）/ amd
#   OCPUS/MEMORY ARM 规格，默认 2 / 12
#   BOOT_GB      引导卷 GB，默认 50（最小 50）
#   OS           ubuntu（默认，24.04）/ oracle（Oracle Linux 9）
#   KEY_FILE     SSH 私钥路径；默认先找当前目录已有的 id_rsa / id_ed25519
#                密钥对，有就复用、不生成新的；没有才新生成（FIPS 环境不
#                支持 ED25519 时自动改生成 RSA 4096，文件名 id_rsa），
#                绝不覆盖已有文件（重名加时间戳后缀）
#   NEW_KEY      =1 时不复用已有密钥，强制新生成一对
#   COMPARTMENT_ID  区间 OCID，默认租户根区间
#   INTERVAL     --tries/--grab 每轮间隔秒，默认 60
#
# 命名与网络默认值（尽量同控制台向导）：
# - VCN/IGW/子网/实例都不填 display-name，用 Oracle 默认名。
# - DNS label 按控制台规则生成：VCN 为 vcn+年月日时分，子网为 subnet+年月日
#   （去掉特殊字符、截到 15 位）。
# - VCN 10.0.0.0/16，公网子网 10.0.0.0/24。
# - 安全列表原有规则不动，只追加一条全开放（全部协议 / 0.0.0.0/0 /
#   有状态，入站出站各一条，已有则不重复加）；新建网络改 Default
#   Security List，复用已有网络改子网实际关联的每个安全列表。
#
# 注意：
# - Always Free 规格只在主区域免费；脚本检测到当前区域不是主区域会警告。
# - 私钥在运行脚本的当前目录，丢了就登不上新机，创建后请自行备份；
#   脚本不打印私钥内容，完成后会提示 cat 查看的命令。

set -u

# 颜色：蓝色=AD/公网IP/登录用户/公钥/私钥，红色=失败/错误，绿色=成功
if [ -t 1 ] || [ -t 2 ]; then
  C_BLUE=$(printf '\033[34m'); C_RED=$(printf '\033[31m')
  C_GREEN=$(printf '\033[32m'); C_RESET=$(printf '\033[0m')
else
  C_BLUE=""; C_RED=""; C_GREEN=""; C_RESET=""
fi
blue()  { printf '%b%s%b' "$C_BLUE" "$1" "$C_RESET"; }
green() { printf '%b%s%b\n' "$C_GREEN" "$1" "$C_RESET"; }
red()   { printf '%b%s%b\n' "$C_RED" "$1" "$C_RESET"; }

START_TS=$(date +%s)
fmt_dur() {
  if [ "$1" -ge 3600 ]; then
    printf '%d小时%d分%d秒' $(($1/3600)) $(($1%3600/60)) $(($1%60))
  elif [ "$1" -ge 60 ]; then
    printf '%d分%d秒' $(($1/60)) $(($1%60))
  else
    printf '%d秒' "$1"
  fi
}
total_time() { fmt_dur $(( $(date +%s) - START_TS )); }
round_time() { fmt_dur $(( $(date +%s) - ROUND_TS )); }

# 等待进度同行刷新（回车覆盖，不刷屏）；非终端时退回逐行输出
if [ -t 2 ]; then PROGRESS_TTY=1; else PROGRESS_TTY=0; fi
progress() {
  if [ "$PROGRESS_TTY" = 1 ]; then printf '\r%s\033[K' "$1" >&2;
  else echo "$1" >&2; fi
}
progress_done() {
  if [ "$PROGRESS_TTY" = 1 ]; then printf '\r\033[K' >&2; fi
}

YES=0; DRY=0; GRAB=0; TRIES=1
while [ $# -gt 0 ]; do
  case "$1" in
    --yes|-y) YES=1 ;;
    --dry-run) DRY=1 ;;
    --grab) GRAB=1 ;;
    --tries) shift; TRIES=${1:-} ;;
    --tries=*) TRIES=${1#--tries=} ;;
    -h|--help) sed -n '2,46p' "$0"; exit 0 ;;
    *) red "未知参数: $1（--yes / --dry-run / --grab / --tries N）" >&2; exit 2 ;;
  esac
  shift
done
case "$TRIES" in
  ''|*[!0-9]*|0) red "--tries 需要正整数，如 --tries 10" >&2; exit 2 ;;
esac

NAME=${NAME:-}
SHAPE_KIND=${SHAPE:-arm}
OCPUS=${OCPUS:-2}; MEMORY=${MEMORY:-12}
BOOT_GB=${BOOT_GB:-50}
OS_KIND=${OS:-ubuntu}
INTERVAL=${INTERVAL:-60}

# 已有完整密钥对（私钥+公钥都在）就复用，不生成新的；
# 只有公钥没有私钥不复用（没私钥登不上）。NEW_KEY=1 强制新生成。
KEY_REUSE=0
if [ "${NEW_KEY:-0}" != 1 ]; then
  if [ -n "${KEY_FILE:-}" ]; then candidates="$KEY_FILE";
  else candidates="./id_rsa ./id_ed25519"; fi
  for c in $candidates; do
    if [ -f "$c" ] && [ -f "$c.pub" ]; then KEY_FILE=$c; KEY_REUSE=1; break; fi
  done
fi
KEY_FILE=${KEY_FILE:-./id_ed25519}
if [ "$KEY_REUSE" != 1 ] && { [ -e "$KEY_FILE" ] || [ -e "$KEY_FILE.pub" ]; }; then
  # 新生成绝不覆盖已有文件：重名就加时间戳后缀
  base="$KEY_FILE-$(date +%Y%m%d-%H%M%S)"
  KEY_FILE=$base; n=1
  while [ -e "$KEY_FILE" ] || [ -e "$KEY_FILE.pub" ]; do
    n=$((n+1)); KEY_FILE="$base-$n"
  done
fi

case "$SHAPE_KIND" in
  arm) SHAPE=VM.Standard.A1.Flex ;;
  amd) SHAPE=VM.Standard.E2.1.Micro ;;
  *) red "SHAPE 只能是 arm 或 amd" >&2; exit 2 ;;
esac
case "$OS_KIND" in
  ubuntu) OS_NAME="Canonical Ubuntu"; OS_VER="24.04"; LOGIN_USER=ubuntu ;;
  oracle) OS_NAME="Oracle Linux";     OS_VER="9";     LOGIN_USER=opc ;;
  *) red "OS 只能是 ubuntu 或 oracle" >&2; exit 2 ;;
esac

command -v oci >/dev/null 2>&1 || { red "找不到 oci CLI，请在 Oracle Cloud Shell 里运行" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { red "需要 python3 解析 JSON" >&2; exit 1; }

# 从 JSON stdin 取 data.<字段>，字段名可带连字符
jget() {
  python3 -c '
import json,sys
d=json.load(sys.stdin).get("data") or {}
v=d.get(sys.argv[1])
print("" if v is None else v)
' "$1"
}

# 给一个安全列表追加全开放规则：原有规则原样保留，
# 入站/出站已有「全部协议 + 0.0.0.0/0 + 有状态」就不重复加。
ensure_open_all() {
  sl_id=$1
  rules=$(oci network security-list get --security-list-id "$sl_id" | python3 -c '
import json,re,sys
d=json.load(sys.stdin).get("data") or {}
# GET 返回连字符键名（is-stateless/tcp-options...），update 入参要驼峰，逐层转换
def camel(o):
    if isinstance(o,dict):
        return {re.sub(r"-([a-z])",lambda m:m.group(1).upper(),k):camel(v)
                for k,v in o.items()}
    if isinstance(o,list):
        return [camel(x) for x in o]
    return o
ing=camel(d.get("ingress-security-rules") or [])
egr=camel(d.get("egress-security-rules") or [])
def has(rules,key):
    return any(r.get("protocol")=="all" and r.get(key)=="0.0.0.0/0"
               and not r.get("isStateless") for r in rules)
changed=False
if not has(ing,"source"):
    ing.append({"protocol":"all","source":"0.0.0.0/0","isStateless":False})
    changed=True
if not has(egr,"destination"):
    egr.append({"protocol":"all","destination":"0.0.0.0/0","isStateless":False})
    changed=True
if changed:
    print(json.dumps(ing))
    print(json.dumps(egr))
')
  if [ -n "$rules" ]; then
    ingress=$(printf '%s\n' "$rules" | sed -n '1p')
    egress=$(printf '%s\n' "$rules" | sed -n '2p')
    oci network security-list update --security-list-id "$sl_id" --force \
      --ingress-security-rules "$ingress" \
      --egress-security-rules "$egress" >/dev/null
    green "安全列表 $sl_id 已追加全开放规则（原有规则保留）"
  else
    green "安全列表 $sl_id 已有全开放规则，不重复加"
  fi
}

# ---- 租户 / 区域 ----
TENANCY=${OCI_TENANCY:-}
if [ -z "$TENANCY" ] && [ -f "$HOME/.oci/config" ]; then
  TENANCY=$(sed -n 's/^tenancy[[:space:]]*=[[:space:]]*//p' "$HOME/.oci/config" | head -n1)
fi
[ -n "$TENANCY" ] || { red "拿不到租户 OCID（OCI_TENANCY 为空且 ~/.oci/config 里没有）" >&2; exit 1; }
COMPARTMENT=${COMPARTMENT_ID:-$TENANCY}
REGION=${OCI_REGION:-"(oci CLI 默认)"}

HOME_REGION=$(oci iam region-subscription list --tenancy-id "$TENANCY" \
  --query 'data[?"is-home-region"]."region-name" | [0]' --raw-output 2>/dev/null || echo "")

# ---- 可用域 ----
ADS=$(oci iam availability-domain list -c "$TENANCY" --all \
  --query 'data[].name' --raw-output 2>/dev/null \
  | python3 -c 'import json,sys; [print(x) for x in json.load(sys.stdin)]' 2>/dev/null)
[ -n "$ADS" ] || { red "查不到可用域，检查 Cloud Shell 登录状态/权限" >&2; exit 1; }

# ---- 镜像（该规格可用的最新版）----
IMAGE_ID=$(oci compute image list -c "$COMPARTMENT" \
  --operating-system "$OS_NAME" --operating-system-version "$OS_VER" \
  --shape "$SHAPE" --sort-by TIMECREATED --sort-order DESC \
  --query 'data[0].id' --raw-output 2>/dev/null)
IMAGE_NAME=$(oci compute image list -c "$COMPARTMENT" \
  --operating-system "$OS_NAME" --operating-system-version "$OS_VER" \
  --shape "$SHAPE" --sort-by TIMECREATED --sort-order DESC \
  --query 'data[0]."display-name"' --raw-output 2>/dev/null)
[ -n "$IMAGE_ID" ] && [ "$IMAGE_ID" != "null" ] || { red "找不到 $OS_NAME $OS_VER / $SHAPE 的镜像" >&2; exit 1; }

# ---- 已有公网子网 ----
SUBNET_ID=$(oci network subnet list -c "$COMPARTMENT" --all \
  --query 'data[?"prohibit-public-ip-on-vnic"==`false`].id | [0]' \
  --raw-output 2>/dev/null)
[ "$SUBNET_ID" = "null" ] && SUBNET_ID=""

echo "=== 预选结果 ==="
echo "实例名:   ${NAME:-（Oracle 默认名）}"
echo "区域:     $REGION（主区域: ${HOME_REGION:-未知}）"
AD_COUNT=$(printf '%s\n' "$ADS" | grep -c .)
echo "可用域:   $(blue "$AD_COUNT 个")（$(blue "$(echo "$ADS" | tr '\n' ' ')")）"
if [ "$SHAPE_KIND" = arm ]; then
  echo "规格:     $SHAPE  ${OCPUS}C/${MEMORY}G"
else
  echo "规格:     $SHAPE"
fi
echo "镜像:     $IMAGE_NAME"
echo "引导卷:   ${BOOT_GB}GB"
if [ "$GRAB" = 1 ]; then
  echo "尝试次数: 无限轮询（--grab，每轮间隔 ${INTERVAL} 秒，Ctrl+C 停止）"
elif [ "$TRIES" -gt 1 ]; then
  echo "尝试次数: $TRIES 轮（--tries $TRIES，每轮间隔 ${INTERVAL} 秒）"
else
  echo "尝试次数: 1 轮（默认，没货不重试；--tries N 可循环尝试）"
fi
if [ -n "$SUBNET_ID" ]; then
  echo "网络:     复用已有公网子网 $SUBNET_ID，并给其关联的安全列表追加全开放"
else
  echo "网络:     无公网子网，将新建 VCN+IGW+路由+子网，Default Security List 追加全开放"
fi
if [ "$KEY_REUSE" = 1 ]; then
  echo "SSH 密钥: 复用已有 $(blue "$KEY_FILE")（不生成新密钥）"
else
  echo "SSH 密钥: 将新生成 $KEY_FILE（FIPS 环境自动改 RSA 4096，不覆盖已有文件）"
fi
if [ -n "$HOME_REGION" ] && [ -n "${OCI_REGION:-}" ] && [ "$OCI_REGION" != "$HOME_REGION" ]; then
  red "警告: 当前区域不是主区域，Always Free 规格在此区域可能收费！"
fi

if [ "$DRY" = 1 ]; then echo "--dry-run：只查不建，到此为止。"; exit 0; fi
if [ "$YES" != 1 ]; then
  printf "按上面创建？[y/N] "
  read -r ans
  case "$ans" in y|Y|yes) ;; *) echo "已取消。"; exit 0 ;; esac
fi

# ---- SSH 密钥（有完整密钥对就复用，没有才新生成一对放当前目录）----
mkdir -p "$(dirname "$KEY_FILE")"
if [ "$KEY_REUSE" = 1 ]; then
  green "复用已有 SSH 密钥: $KEY_FILE（不生成新密钥）"
elif ssh-keygen -t ed25519 -N '' -f "$KEY_FILE" >/dev/null 2>&1; then
  green "已生成 SSH 密钥: $KEY_FILE（ED25519，私钥请自行备份）"
else
  # Cloud Shell 是 FIPS 模式，不允许 ED25519，改 RSA 4096
  rm -f "$KEY_FILE" "$KEY_FILE.pub"
  case "$KEY_FILE" in
    *id_ed25519*) KEY_FILE=$(printf '%s' "$KEY_FILE" | sed 's/id_ed25519/id_rsa/') ;;
  esac
  if [ -e "$KEY_FILE" ] || [ -e "$KEY_FILE.pub" ]; then
    base="$KEY_FILE-$(date +%Y%m%d-%H%M%S)"
    KEY_FILE=$base; n=1
    while [ -e "$KEY_FILE" ] || [ -e "$KEY_FILE.pub" ]; do
      n=$((n+1)); KEY_FILE="$base-$n"
    done
  fi
  echo "ED25519 不可用（FIPS 模式），改生成 RSA 4096 密钥: $KEY_FILE"
  ssh-keygen -t rsa -b 4096 -N '' -f "$KEY_FILE" >/dev/null || {
    red "SSH 密钥生成失败" >&2; exit 1; }
  green "已生成 SSH 密钥: $KEY_FILE（RSA 4096，私钥请自行备份）"
fi
[ -f "$KEY_FILE.pub" ] || { red "SSH 公钥文件不存在: $KEY_FILE.pub" >&2; exit 1; }

# ---- 网络 ----
if [ -z "$SUBNET_ID" ]; then
  echo "新建网络..."
  VCN_JSON=$(oci network vcn create -c "$COMPARTMENT" \
    --dns-label "vcn$(date +%Y%m%d%H%M)" \
    --cidr-blocks '["10.0.0.0/16"]' --wait-for-state AVAILABLE)
  VCN_ID=$(echo "$VCN_JSON" | jget id)
  RT_ID=$(echo "$VCN_JSON" | jget default-route-table-id)
  SL_ID=$(echo "$VCN_JSON" | jget default-security-list-id)

  IGW_ID=$(oci network internet-gateway create -c "$COMPARTMENT" \
    --vcn-id "$VCN_ID" --is-enabled true \
    --wait-for-state AVAILABLE --query 'data.id' --raw-output)

  oci network route-table update --rt-id "$RT_ID" --force \
    --route-rules "[{\"destination\":\"0.0.0.0/0\",\"destinationType\":\"CIDR_BLOCK\",\"networkEntityId\":\"$IGW_ID\"}]" \
    >/dev/null

  ensure_open_all "$SL_ID"

  SUBNET_ID=$(oci network subnet create -c "$COMPARTMENT" --vcn-id "$VCN_ID" \
    --dns-label "subnet$(date +%Y%m%d)" \
    --cidr-block 10.0.0.0/24 --route-table-id "$RT_ID" \
    --security-list-ids "[\"$SL_ID\"]" \
    --wait-for-state AVAILABLE --query 'data.id' --raw-output)
  green "网络建好，子网: $SUBNET_ID"
else
  # 复用已有网络：给子网实际关联的每个安全列表追加全开放
  # （向导建的网络关联的就是 Default Security List，自定义的也一并处理）。
  for sl in $(oci network subnet get --subnet-id "$SUBNET_ID" \
      --query 'data."security-list-ids"' --raw-output \
      | python3 -c 'import json,sys; [print(x) for x in json.load(sys.stdin)]'); do
    ensure_open_all "$sl"
  done
fi

# ---- 创建（逐 AD 试；--grab 时循环重试）----
try_launch() {
  ad=$1
  set -- -c "$COMPARTMENT" --availability-domain "$ad"
  if [ -n "$NAME" ]; then set -- "$@" --display-name "$NAME"; fi
  set -- "$@" --shape "$SHAPE"
  if [ "$SHAPE_KIND" = arm ]; then
    set -- "$@" --shape-config "{\"ocpus\":$OCPUS,\"memoryInGBs\":$MEMORY}"
  fi
  set -- "$@" --image-id "$IMAGE_ID" --subnet-id "$SUBNET_ID" \
    --assign-public-ip true --boot-volume-size-in-gbs "$BOOT_GB" \
    --ssh-authorized-keys-file "$KEY_FILE.pub"
  # stdout/stderr 都落文件：oci 的错误不一定走 stderr，只抓一边会丢。
  # 后台跑 + 每 10 秒报一次已等秒数，创建请求本身慢时也不静默。
  oci compute instance launch "$@" \
    --query 'data.id' --raw-output >"$OUT_FILE" 2>"$ERR_FILE" &
  launch_pid=$!
  waited=0
  while kill -0 "$launch_pid" 2>/dev/null; do
    sleep 10; waited=$((waited+10))
    if kill -0 "$launch_pid" 2>/dev/null; then
      progress "  等待创建结果: 已等 ${waited} 秒..."
    fi
  done
  progress_done
  wait "$launch_pid"; rc=$?
  if [ "$rc" != 0 ]; then return $rc; fi
  id=$(cat "$OUT_FILE")
  # 自己轮询状态，每 10 秒报一次，不静默等待
  waited=0
  while :; do
    state=$(oci compute instance get --instance-id "$id" \
      --query 'data."lifecycle-state"' --raw-output 2>/dev/null)
    progress "实例状态: ${state:-未知}（已等 ${waited} 秒）"
    case "$state" in
      RUNNING) echo "" >&2; break ;;
      TERMINATED|TERMINATING)
        echo "" >&2; echo "实例已终止: $state" >"$ERR_FILE"; return 1 ;;
    esac
    if [ "$waited" -ge 300 ]; then
      echo "" >&2
      red "等 RUNNING 超过 5 分钟，实例已创建但状态仍是 ${state:-未知}，继续输出信息" >&2
      break
    fi
    sleep 10; waited=$((waited+10))
  done
  printf '%s\n' "$id"
  return 0
}

# 轮间等待：每 10 秒报一次还剩多久，不静默
wait_interval() {
  remain=$INTERVAL
  while [ "$remain" -gt 0 ]; do
    progress "等待中: ${remain} 秒后第 $((round+1)) 轮重试（Ctrl+C 停止）..."
    if [ "$remain" -gt 10 ]; then sleep 10; remain=$((remain-10));
    else sleep "$remain"; remain=0; fi
  done
  progress_done
}

ERR_FILE=$(mktemp); OUT_FILE=$(mktemp)
trap 'rm -f "$ERR_FILE" "$OUT_FILE"' EXIT INT TERM
INSTANCE_ID=""
round=0
while [ -z "$INSTANCE_ID" ]; do
  round=$((round+1)); ROUND_TS=$(date +%s)
  for ad in $ADS; do
    echo "尝试创建: $(blue "$ad")（第 $round 轮，共 $AD_COUNT 个 AD）..."
    if id=$(try_launch "$ad"); then
      INSTANCE_ID=$id
      green "创建成功: $INSTANCE_ID"
      break
    fi
    if grep -qi 'out of host capacity\|Out of capacity' "$ERR_FILE" "$OUT_FILE"; then
      red "  $ad 没货（Out of host capacity，第 $round 轮时长 $(round_time)）"
    else
      red "创建失败，错误如下：" >&2
      printf '%b' "$C_RED" >&2; cat "$ERR_FILE" "$OUT_FILE" >&2; printf '%b' "$C_RESET" >&2
      red "总时长: $(total_time)" >&2
      exit 1
    fi
  done
  if [ -z "$INSTANCE_ID" ]; then
    if [ "$GRAB" = 1 ] || [ "$round" -lt "$TRIES" ]; then
      if [ "$GRAB" = 1 ]; then
        red "全部 AD 没货（第 $round 轮），${INTERVAL} 秒后重试..."
      else
        red "全部 AD 没货（第 $round/$TRIES 轮），${INTERVAL} 秒后重试..."
      fi
      wait_interval
    else
      red "全部 AD 没货（已尝试 $round 轮，总时长 $(total_time)）。" >&2
      echo "可循环尝试: sh oci-create.sh --tries 10（每轮间隔 ${INTERVAL} 秒）" >&2
      echo "或无限轮询: sh oci-create.sh --grab" >&2
      exit 1
    fi
  fi
done

# ---- 实例名 / 公网 IP ----
INSTANCE_NAME=$(oci compute instance get --instance-id "$INSTANCE_ID" \
  --query 'data."display-name"' --raw-output 2>/dev/null)
VNIC_ID=$(oci compute vnic-attachment list -c "$COMPARTMENT" \
  --instance-id "$INSTANCE_ID" --query 'data[0]."vnic-id"' --raw-output)
PUBLIC_IP=$(oci network vnic get --vnic-id "$VNIC_ID" \
  --query 'data."public-ip"' --raw-output)

echo ""
green "=== 完成 ==="
echo "实例:   ${INSTANCE_NAME:-$NAME}"
echo "OCID:   $INSTANCE_ID"
echo "公网IP: $(blue "$PUBLIC_IP")"
echo "登录用户: $(blue "$LOGIN_USER")"
echo "SSH:    ssh -i $KEY_FILE $LOGIN_USER@$PUBLIC_IP"
echo "查看公钥: cat $(blue "$KEY_FILE.pub")"
echo "查看私钥: cat $(blue "$KEY_FILE")"
echo "总时长: $(total_time)（尝试 $round 轮）"
echo "（开机后 cloud-init 还要一两分钟，SSH 连不上稍等再试）"
