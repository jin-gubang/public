#!/bin/sh
# oci-instance-resize.sh — 在 Oracle Cloud Shell 里给 ARM 实例扩容（改 CPU/内存）
#
# Cloud Shell 已预装 oci CLI 并以当前用户身份登录，无需 API 密钥配置。
# 脚本自动完成：列出当前区域的 ARM 实例（A1/A2 Flex）→ 数字选择 →
# 输入 CPU/内存目标值 → 校验（与原值完全相同报错）→ 修改实例 →
# 等待生效，全程显示时长；没货（Out of host capacity）可按尝试次数重试。
#
# 用法：
#   sh oci-instance-resize.sh               # 交互选择、输入目标值和尝试次数
#   sh oci-instance-resize.sh --cpu 4 --memory 24 --tries 20
#   sh oci-instance-resize.sh --cpu 2 --memory 12 --tries 20
#                                           # 目标值/重试次数用参数给，不再逐个问
#                                           # （也支持 --cpu=4 写法；只给一部分也可以，
#                                           #   没给的照常交互输入；实例仍数字选择）
#   sh oci-instance-resize.sh --dry-run     # 只列实例，不修改
#
# 可调环境变量：
#   INTERVAL     重试间隔秒，默认 60
#   COMPARTMENT_ID  区间 OCID，默认租户根区间
#
# 注意：
# - 实例运行中改规格会被重启（Oracle 官方行为），改之前确认业务能停；
#   应用关机慢可能被强制停，建议先在系统里停好服务。
# - 扩容可能超免费额度收费：Always Free ARM 合计 2C12G（PAYG 账号
#   免费额度 4C24G），超了按量计费，脚本不替你判断账号类型。
# - 只有没货才重试；权限/限额/参数错误直接报错退出。

set -u
START_TS=$(date +%s)

if [ -t 1 ] || [ -t 2 ]; then
  C_BLUE=$(printf '\033[34m'); C_RED=$(printf '\033[31m')
  C_GREEN=$(printf '\033[32m'); C_RESET=$(printf '\033[0m')
else
  C_BLUE=""; C_RED=""; C_GREEN=""; C_RESET=""
fi
blue()  { printf '%b%s%b' "$C_BLUE" "$1" "$C_RESET"; }
red()   { printf '%b%s%b\n' "$C_RED" "$1" "$C_RESET"; }
green() { printf '%b%s%b\n' "$C_GREEN" "$1" "$C_RESET"; }

fmt_dur() {
  s=$1
  if [ "$s" -lt 60 ]; then echo "${s}秒"
  elif [ "$s" -lt 3600 ]; then echo "$((s/60))分$((s%60))秒"
  else echo "$((s/3600))小时$(((s%3600)/60))分$((s%60))秒"; fi
}
total_dur() { fmt_dur $(( $(date +%s) - START_TS )); }

# 同行刷新等待提示（非终端退回逐行）
wait_line() {
  if [ -t 1 ]; then printf '\r  %s\033[K' "$1"; else echo "  $1"; fi
}
wait_clear() { [ -t 1 ] && printf '\r\033[K'; }

DRY_RUN=0
ARG_CPU=""; ARG_MEM=""; ARG_TRIES=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --cpu)    [ $# -ge 2 ] || { red "错误: --cpu 后面要跟 CPU 目标值，如 --cpu 4" >&2; exit 1; }
              ARG_CPU=$2; shift ;;
    --cpu=*)  ARG_CPU=${1#--cpu=} ;;
    --memory) [ $# -ge 2 ] || { red "错误: --memory 后面要跟内存目标值（GB），如 --memory 24" >&2; exit 1; }
              ARG_MEM=$2; shift ;;
    --memory=*) ARG_MEM=${1#--memory=} ;;
    --tries)  [ $# -ge 2 ] || { red "错误: --tries 后面要跟重试次数，如 --tries 10" >&2; exit 1; }
              ARG_TRIES=$2; shift ;;
    --tries=*) ARG_TRIES=${1#--tries=} ;;
    *) red "未知参数: $1（支持 --cpu N / --memory N / --tries N / --dry-run）" >&2; exit 1 ;;
  esac
  shift
done
# 参数先校验，错了在列实例之前就退出
for _v in "$ARG_CPU" "$ARG_MEM"; do
  if [ -n "$_v" ]; then
    python3 -c "import sys; v=float(sys.argv[1]); sys.exit(0 if v>0 else 1)" "$_v" 2>/dev/null \
      || { red "错误: --cpu/--memory 必须是大于 0 的数字，收到: $_v" >&2; exit 1; }
  fi
done
if [ -n "$ARG_TRIES" ]; then
  case "$ARG_TRIES" in
    ''|*[!0-9]*) red "错误: --tries 必须是正整数，收到: $ARG_TRIES" >&2; exit 1 ;;
  esac
  [ "$ARG_TRIES" -ge 1 ] || { red "错误: --tries 必须 >= 1" >&2; exit 1; }
fi

command -v oci >/dev/null 2>&1 || { red "找不到 oci 命令，请在 Oracle Cloud Shell 里运行" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { red "找不到 python3" >&2; exit 1; }

TENANCY=${OCI_TENANCY:-}
if [ -z "$TENANCY" ] && [ -f "$HOME/.oci/config" ]; then
  TENANCY=$(sed -n 's/^tenancy[[:space:]]*=[[:space:]]*//p' "$HOME/.oci/config" | head -1)
fi
[ -n "$TENANCY" ] || { red "拿不到租户 OCID（OCI_TENANCY 为空且 ~/.oci/config 里没有）" >&2; exit 1; }
COMPARTMENT=${COMPARTMENT_ID:-$TENANCY}
REGION=${OCI_REGION:-"(oci CLI 默认)"}
INTERVAL=${INTERVAL:-60}

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT INT TERM

echo "区域: $(blue "$REGION")，正在列出 ARM 实例..."
if ! oci compute instance list --compartment-id "$COMPARTMENT" --all \
     > "$TMP_DIR/instances.json" 2> "$TMP_DIR/list.err"; then
  red "列实例失败，错误如下：" >&2
  cat "$TMP_DIR/list.err" >&2
  exit 1
fi

# 解析 ARM 实例（A1/A2 Flex，未终止），输出编号列表并写 TSV 供选择
python3 - "$TMP_DIR/instances.json" "$TMP_DIR/list.tsv" <<'PY'
import json, sys
data = json.load(open(sys.argv[1])).get("data", [])
rows = []
for i in data:
    shape = i.get("shape", "")
    if "A1.Flex" not in shape and "A2.Flex" not in shape:
        continue
    if i.get("lifecycle-state") in ("TERMINATED", "TERMINATING"):
        continue
    cfg = i.get("shape-config") or {}
    def num(v):
        return int(v) if isinstance(v,(int,float)) and float(v)==int(v) else v
    rows.append((i.get("id",""), i.get("display-name","(无名)"),
                 num(cfg.get("ocpus","?")), num(cfg.get("memory-in-gbs","?")),
                 i.get("lifecycle-state","?"), shape,
                 i.get("availability-domain","")))
with open(sys.argv[2], "w") as f:
    for r in rows:
        f.write("\t".join(str(x) for x in r) + "\n")
if not rows:
    print("当前区域没有 ARM 实例。")
    sys.exit(2)
print("")
print("ARM 实例列表：")
for n, r in enumerate(rows, 1):
    print(f"  {n}. {r[1]}  CPU {r[2]}  内存 {r[3]}GB  [{r[4]}]  {r[5]}")
PY
[ $? -eq 0 ] || exit 1
COUNT=$(wc -l < "$TMP_DIR/list.tsv" | tr -d ' ')

if [ "$DRY_RUN" = 1 ]; then
  echo ""
  echo "--dry-run：只列实例，不修改。"
  exit 0
fi

printf '\n选择要扩容的实例编号 [1-%s]: ' "$COUNT"
read -r CHOICE
case "$CHOICE" in
  ''|*[!0-9]*) red "错误: 编号必须是数字，收到: $CHOICE" >&2; exit 1 ;;
esac
if [ "$CHOICE" -lt 1 ] || [ "$CHOICE" -gt "$COUNT" ]; then
  red "错误: 编号超出范围 1-$COUNT，收到: $CHOICE" >&2; exit 1
fi
LINE=$(sed -n "${CHOICE}p" "$TMP_DIR/list.tsv")
INST_ID=$(printf '%s' "$LINE" | cut -f1)
INST_NAME=$(printf '%s' "$LINE" | cut -f2)
OLD_CPU=$(printf '%s' "$LINE" | cut -f3)
OLD_MEM=$(printf '%s' "$LINE" | cut -f4)
STATE=$(printf '%s' "$LINE" | cut -f5)

echo ""
echo "已选择: $(blue "$INST_NAME")  当前 CPU $OLD_CPU  内存 ${OLD_MEM}GB  状态 $STATE"
if [ -n "$ARG_CPU" ]; then
  NEW_CPU=$ARG_CPU
  echo "CPU 目标值: $NEW_CPU（参数 --cpu）"
else
  printf '输入 CPU 目标值（OCPU，如 4）: '
  read -r NEW_CPU
fi
if [ -n "$ARG_MEM" ]; then
  NEW_MEM=$ARG_MEM
  echo "内存目标值: ${NEW_MEM}GB（参数 --memory）"
else
  printf '输入内存目标值（GB，如 24）: '
  read -r NEW_MEM
fi

# 校验：正数；与原值完全相同报错
python3 - "$OLD_CPU" "$OLD_MEM" "$NEW_CPU" "$NEW_MEM" <<'PY'
import sys
old_cpu, old_mem, new_cpu, new_mem = sys.argv[1:5]
try:
    nc, nm = float(new_cpu), float(new_mem)
except ValueError:
    print("错误: CPU 和内存目标值必须是数字。", file=sys.stderr); sys.exit(1)
if nc <= 0 or nm <= 0:
    print("错误: CPU 和内存目标值必须大于 0。", file=sys.stderr); sys.exit(1)
if nc == float(old_cpu) and nm == float(old_mem):
    print(f"错误: 目标值与原值没有变化（CPU {old_cpu} / 内存 {old_mem}GB），不修改。", file=sys.stderr)
    sys.exit(1)
PY
[ $? -eq 0 ] || exit 1
# 整数去掉小数点尾巴，拼 shape-config
NEW_CPU_JSON=$(python3 -c "v=float('$NEW_CPU'); print(int(v) if v==int(v) else v)")
NEW_MEM_JSON=$(python3 -c "v=float('$NEW_MEM'); print(int(v) if v==int(v) else v)")

if [ -n "$ARG_TRIES" ]; then
  TRIES=$ARG_TRIES
  echo "尝试次数: $TRIES（参数 --tries，间隔 ${INTERVAL} 秒）"
else
  printf '输入尝试次数（没货时重试，默认 1）: '
  read -r TRIES
  [ -n "$TRIES" ] || TRIES=1
fi
case "$TRIES" in
  ''|*[!0-9]*) red "错误: 尝试次数必须是正整数，收到: $TRIES" >&2; exit 1 ;;
esac
[ "$TRIES" -ge 1 ] || { red "错误: 尝试次数必须 >= 1" >&2; exit 1; }

echo ""
echo "将修改: $(blue "$INST_NAME")  CPU $OLD_CPU -> $NEW_CPU_JSON，内存 ${OLD_MEM}GB -> ${NEW_MEM_JSON}GB，尝试 $TRIES 次（间隔 ${INTERVAL} 秒）"
if [ "$STATE" = "RUNNING" ]; then
  red "警告: 实例运行中，改规格会被重启，确认业务能停再继续。"
fi
printf '确认修改？[y/N] '
read -r ans
case "$ans" in
  y|Y|yes|YES) ;;
  *) echo "已取消。"; exit 0 ;;
esac

ATTEMPT=1
while [ "$ATTEMPT" -le "$TRIES" ]; do
  ROUND_START=$(date +%s)
  echo ""
  echo "尝试修改: $INST_NAME（第 $ATTEMPT/$TRIES 次）..."
  oci compute instance update --instance-id "$INST_ID" --force \
    --shape-config "{\"ocpus\": $NEW_CPU_JSON, \"memoryInGBs\": $NEW_MEM_JSON}" \
    > "$TMP_DIR/update.out" 2> "$TMP_DIR/update.err" &
  PID=$!
  while kill -0 "$PID" 2>/dev/null; do
    sleep 1
    ELAPSED=$(( $(date +%s) - ROUND_START ))
    if [ "$ELAPSED" -ge 10 ] && [ $((ELAPSED % 10)) -eq 0 ]; then
      wait_line "等待修改结果: 已等 ${ELAPSED} 秒..."
    fi
  done
  wait "$PID"; RC=$?
  wait_clear
  ROUND_DUR=$(fmt_dur $(( $(date +%s) - ROUND_START )))

  if [ "$RC" -eq 0 ]; then
    green "修改请求已接受（本轮时长 $ROUND_DUR），等待实例生效..."
    # 轮询状态与规格，直到规格变成目标值且状态稳定（RUNNING/STOPPED）
    WAIT_START=$(date +%s)
    while :; do
      INFO=$(oci compute instance get --instance-id "$INST_ID" \
        --query 'data.{state:"lifecycle-state",ocpus:"shape-config".ocpus,mem:"shape-config"."memory-in-gbs"}' \
        --output json 2>/dev/null || echo '{}')
      CUR_STATE=$(printf '%s' "$INFO" | python3 -c "import json,sys; print(json.load(sys.stdin).get('state','?'))" 2>/dev/null || echo '?')
      CUR_CPU=$(printf '%s' "$INFO" | python3 -c "import json,sys; print(json.load(sys.stdin).get('ocpus','?'))" 2>/dev/null || echo '?')
      CUR_MEM=$(printf '%s' "$INFO" | python3 -c "import json,sys; print(json.load(sys.stdin).get('mem','?'))" 2>/dev/null || echo '?')
      ELAPSED=$(( $(date +%s) - WAIT_START ))
      if python3 -c "import sys; sys.exit(0 if float('$CUR_CPU')==float('$NEW_CPU_JSON') and float('$CUR_MEM')==float('$NEW_MEM_JSON') else 1)" 2>/dev/null \
         && { [ "$CUR_STATE" = "RUNNING" ] || [ "$CUR_STATE" = "STOPPED" ]; }; then
        wait_clear
        green "扩容完成: $INST_NAME  CPU $OLD_CPU -> $CUR_CPU，内存 ${OLD_MEM}GB -> ${CUR_MEM}GB，状态 $CUR_STATE"
        echo "等待生效时长: $(fmt_dur "$ELAPSED")，总时长: $(total_dur)（尝试 $ATTEMPT 次）"
        exit 0
      fi
      wait_line "等待生效: 状态 $CUR_STATE，当前 CPU $CUR_CPU / 内存 ${CUR_MEM}GB，已等 ${ELAPSED} 秒..."
      sleep 10
    done
  fi

  # 失败：没货可重试，其他错误直接退出
  if grep -qi "out of host capacity\|out of capacity" "$TMP_DIR/update.out" "$TMP_DIR/update.err"; then
    red "$INST_NAME 没货（Out of host capacity，第 $ATTEMPT 次时长 $ROUND_DUR）"
    if [ "$ATTEMPT" -lt "$TRIES" ]; then
      LEFT=$INTERVAL
      while [ "$LEFT" -gt 0 ]; do
        wait_line "等待中: $LEFT 秒后第 $((ATTEMPT+1)) 次重试（Ctrl+C 停止）..."
        STEP=10; [ "$LEFT" -lt 10 ] && STEP=$LEFT
        sleep "$STEP"; LEFT=$((LEFT-STEP))
      done
      wait_clear
      ATTEMPT=$((ATTEMPT+1))
      continue
    fi
    red "全部 $TRIES 次都没货（总时长 $(total_dur)）。可加大尝试次数再跑: sh oci-instance-resize.sh --cpu $NEW_CPU_JSON --memory $NEW_MEM_JSON --tries 20"
    exit 1
  fi

  red "修改失败，错误如下（本轮时长 $ROUND_DUR，总时长 $(total_dur)）：" >&2
  cat "$TMP_DIR/update.out" "$TMP_DIR/update.err" >&2
  exit 1
done
