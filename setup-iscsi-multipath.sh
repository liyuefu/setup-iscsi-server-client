#!/usr/bin/env bash
# ============================================================
# setup-iscsi-multipath.sh — 为 iSCSI 客户端配置第二条路径和 multipath
#
# 用法 (在 KVM 宿主机上运行，需能 ssh root@<IP> 免密登录服务器和客户端):
#   ./setup-iscsi-multipath.sh -c iscsi-multipath.conf
#   ./setup-iscsi-multipath.sh -c iscsi-multipath.conf -i 192.168.122.127   # 只处理指定客户端
#
# 前提：已运行 setup-iscsi-server.sh 和 setup-iscsi-client.sh。配置项见 iscsi-multipath.conf。
# 可重复执行：已完成的步骤会跳过。
# ============================================================
set -euo pipefail

log()  { echo -e "\e[32m[$(date +%T)]\e[0m $*"; }
warn() { echo -e "\e[33m[WARN]\e[0m $*" >&2; }
die()  { echo -e "\e[31m[ERROR]\e[0m $*" >&2; exit 1; }
trap 'echo -e "\e[31m[ERROR]\e[0m 第 $LINENO 行命令失败，配置中止" >&2' ERR
# ssh 会把参数拼成一行交给远端 shell 重新拆分，含空格的参数必须先转义
rargs() { printf '%q ' "$@"; }
usage() { sed -n '3,10p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }

# ---------- 1. 解析参数并加载配置 ----------
CONF=""; OPT_IPS=""
while getopts "c:i:h" opt; do
  case $opt in
    c) CONF=$OPTARG ;;  i) OPT_IPS=$OPTARG ;;  *) usage ;;
  esac
done
[[ -n $CONF ]] || usage
[[ -f $CONF ]] || die "配置文件不存在: $CONF"
# shellcheck source=/dev/null
source "$CONF"
[[ -n $OPT_IPS ]] && CLIENT_IPS=$OPT_IPS

: "${SERVER_IP:=}" "${CLIENT_IPS:=}" "${STORAGE_NET:=iscsi-net}" "${STORAGE_SUBNET:=192.168.100}"
: "${SERVER_IP2:=${STORAGE_SUBNET}.10}" "${MPATH_ALIASES:=}" "${REPLACEMENT_TIMEOUT:=15}" "${FAILOVER_TEST:=yes}"
VIRSH="virsh -c qemu:///system"
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10)

[[ -n $SERVER_IP  ]] || die "SERVER_IP 未设置"
[[ -n $CLIENT_IPS ]] || die "CLIENT_IPS 未设置"
[[ $STORAGE_SUBNET =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "STORAGE_SUBNET 格式应为三段，如 192.168.100"
[[ $SERVER_IP2 == "$STORAGE_SUBNET".* ]] || die "SERVER_IP2 ($SERVER_IP2) 不在 $STORAGE_SUBNET.0/24 内"
[[ $REPLACEMENT_TIMEOUT =~ ^[0-9]+$ ]] || die "REPLACEMENT_TIMEOUT 必须是数字"
[[ $FAILOVER_TEST == yes || $FAILOVER_TEST == no ]] || die "FAILOVER_TEST 只能是 yes 或 no"

ssh_to() { local ip=$1; shift; ssh "${SSH_OPTS[@]}" "root@$ip" "$@"; }
for ip in $SERVER_IP $CLIENT_IPS; do
  ssh_to "$ip" true 2>/dev/null || die "无法免密登录 root@$ip，请先执行: ssh-copy-id root@$ip"
done

# 根据管理 IP 找虚拟机
find_vm() {
  local ip=$1 d src
  for d in $($VIRSH list --name); do
    for src in lease agent arp; do
      $VIRSH domifaddr "$d" --source "$src" 2>/dev/null | grep -F " $ip/" >/dev/null && { echo "$d"; return; }
    done
  done
  die "找不到 IP 为 $ip 的运行中虚拟机"
}

# ---------- 2. 存储网络 ----------
if ! $VIRSH net-info "$STORAGE_NET" &>/dev/null; then
  log "创建隔离网络 $STORAGE_NET ($STORAGE_SUBNET.0/24)"
  xml=$(mktemp); trap 'rm -f "$xml"' EXIT
  cat > "$xml" <<EOF
<network>
  <name>$STORAGE_NET</name>
  <ip address='$STORAGE_SUBNET.1' netmask='255.255.255.0'>
    <dhcp><range start='$STORAGE_SUBNET.100' end='$STORAGE_SUBNET.199'/></dhcp>
  </ip>
</network>
EOF
  $VIRSH net-define "$xml" >/dev/null
fi
$VIRSH net-info "$STORAGE_NET" | grep 'Active:.*yes' >/dev/null    || $VIRSH net-start "$STORAGE_NET" >/dev/null
$VIRSH net-info "$STORAGE_NET" | grep 'Autostart:.*yes' >/dev/null || $VIRSH net-autostart "$STORAGE_NET" >/dev/null

# 给虚拟机加一块存储网卡并在系统内配置 IP；输出: 网卡名 存储IP
# 用法: ensure_nic <管理IP> <static IP | dhcp>
ensure_nic() {
  local ip=$1 addr=$2 vm mac
  vm=$(find_vm "$ip")
  mac=$($VIRSH domiflist "$vm" | awk -v n="$STORAGE_NET" '!f && $3==n{print $5; f=1}')
  if [[ -z $mac ]]; then
    log "  $vm 添加 $STORAGE_NET 网卡" >&2
    $VIRSH attach-interface "$vm" network "$STORAGE_NET" --model virtio --live --config >/dev/null
    mac=$($VIRSH domiflist "$vm" | awk -v n="$STORAGE_NET" '!f && $3==n{print $5; f=1}')
  fi
  ssh_to "$ip" "bash -s -- $(rargs "$mac" "$addr" "$STORAGE_NET")" <<'REMOTE'
set -euo pipefail
MAC=$1 ADDR=$2 CON=$3
IF=""
for i in $(seq 1 15); do
  IF=$(ip -o link | awk -v m="$MAC" 'tolower($0) ~ m {sub(":","",$2); print $2; exit}')
  [[ -n $IF ]] && break; sleep 1
done
[[ -n $IF ]] || { echo "找不到 MAC 为 $MAC 的网卡" >&2; exit 1; }
if ! nmcli -t -f NAME con show | grep -qx "$CON"; then
  if [[ $ADDR == dhcp ]]; then
    nmcli con add type ethernet ifname "$IF" con-name "$CON" ipv4.method auto \
      ipv4.never-default yes ipv4.ignore-auto-dns yes ipv6.method disabled >/dev/null
  else
    nmcli con add type ethernet ifname "$IF" con-name "$CON" ipv4.method manual \
      ipv4.addresses "$ADDR/24" ipv4.never-default yes ipv6.method disabled >/dev/null
  fi
fi
nmcli con up "$CON" >/dev/null
for i in $(seq 1 20); do
  A=$(ip -4 -o addr show dev "$IF" | awk '{split($4,a,"/"); print a[1]; exit}')
  [[ -n $A ]] && break; sleep 1
done
[[ -n $A ]] || { echo "$IF 没有获取到 IP" >&2; exit 1; }
echo "$IF $A"
REMOTE
}

# ---------- 3. 服务器：存储网卡 + 第二个 portal ----------
log "服务器 $SERVER_IP"
read -r SRV_IF SRV_A < <(ensure_nic "$SERVER_IP" "$SERVER_IP2")
[[ $SRV_A == "$SERVER_IP2" ]] || die "服务器存储网卡 IP 是 $SRV_A，不是 $SERVER_IP2"
log "  存储网卡 $SRV_IF: $SRV_A"

mapfile -t tgts < <(ssh_to "$SERVER_IP" 'ls /sys/kernel/config/target/iscsi/ 2>/dev/null | grep "^iqn\."')
(( ${#tgts[@]} == 1 )) || die "服务器上有 ${#tgts[@]} 个 target，本脚本只支持 1 个"
TARGET=${tgts[0]}
TPG=/sys/kernel/config/target/iscsi/$TARGET/tpgt_1
LUN_COUNT=$(ssh_to "$SERVER_IP" "ls $(rargs "$TPG/lun") | wc -l")
if ssh_to "$SERVER_IP" "test -d $(rargs "$TPG/np/$SERVER_IP2:3260")"; then
  log "  portal $SERVER_IP2:3260 已存在"
else
  ssh_to "$SERVER_IP" "targetcli $(rargs "/iscsi/$TARGET/tpg1/portals") create $(rargs "$SERVER_IP2") 3260 >/dev/null && targetcli saveconfig >/dev/null"
  log "  已添加 portal $SERVER_IP2:3260"
fi
# portal 绑定在具体 IP 上：开机时让 target 等网络就绪（IP 配好）后再恢复配置
ssh_to "$SERVER_IP" 'f=/etc/systemd/system/target.service.d/10-network-online.conf
  [[ -f $f ]] || { mkdir -p "${f%/*}"
    printf "[Unit]\nWants=network-online.target\nAfter=network-online.target\n" > "$f"
    systemctl daemon-reload; }'
log "  target: $TARGET  LUN 数: $LUN_COUNT  portals: $(ssh_to "$SERVER_IP" "ls $(rargs "$TPG/np")" | tr '\n' ' ')"

# ---------- 4. 客户端：存储网卡 + 第二条路径登录 + multipath ----------
setup_client() {
  local CIP=$1 CIF CA
  log "客户端 $CIP"
  ssh_to "$CIP" "iscsiadm -m session 2>/dev/null | grep -qF $(rargs "$SERVER_IP:3260,1 $TARGET")" \
    || die "客户端 $CIP 尚未通过 $SERVER_IP 登录 $TARGET，请先运行 setup-iscsi-client.sh"
  read -r CIF CA < <(ensure_nic "$CIP" dhcp)
  log "  存储网卡 $CIF: $CA"

  ssh_to "$CIP" "bash -s -- $(rargs "$SERVER_IP" "$SERVER_IP2" "$TARGET" "$LUN_COUNT" "$MPATH_ALIASES" "$REPLACEMENT_TIMEOUT")" <<'REMOTE'
set -euo pipefail
SRV1=$1 SRV2=$2 TARGET=$3 NLUN=$4 ALIASES=$5 TMO=$6
say() { echo "    [$(hostname -s)] $*"; }

ping -c 2 -W 2 "$SRV2" >/dev/null || { echo "存储网络不通: ping $SRV2 失败" >&2; exit 1; }

# 4.1 缩短路径故障切换时间：新记录用 iscsid.conf，已有记录逐个更新
sed -i -E "s/^#?\s*node\.session\.timeo\.replacement_timeout\s*=.*/node.session.timeo.replacement_timeout = $TMO/" /etc/iscsi/iscsid.conf

# 4.2 第二条路径
if iscsiadm -m session 2>/dev/null | grep -qF "$SRV2:3260,1 $TARGET"; then
  say "第二条路径 $SRV2 已登录"
else
  iscsiadm -m discovery -t st -p "$SRV2" >/dev/null
  iscsiadm -m node -T "$TARGET" -p "$SRV2" --login >/dev/null
  say "已通过 $SRV2 登录第二条路径"
fi
# discovery 会返回服务器上的所有 portal，只保留我们要的两条，避免登录到不可达的地址
for rec in $(iscsiadm -m node 2>/dev/null | awk -v t="$TARGET" '$2==t{split($1,a,","); print a[1]}'); do
  p=${rec%:*}
  if [[ $p != "$SRV1" && $p != "$SRV2" ]]; then iscsiadm -m node -T "$TARGET" -p "$rec" -o delete || true; fi
done
for p in "$SRV1" "$SRV2"; do
  iscsiadm -m node -T "$TARGET" -p "$p" -o update -n node.startup -v automatic
  iscsiadm -m node -T "$TARGET" -p "$p" -o update -n node.session.timeo.replacement_timeout -v "$TMO"
done
# 已登录会话的超时不能在线修改：超时不对的路径登出再登录（另一条路径保持在线）
for p in "$SRV1" "$SRV2"; do
  for s in /sys/class/iscsi_session/session*; do
    [[ $(cat "$s/targetname") == "$TARGET" ]] || continue
    conn=$(ls -d "$s"/device/connection*/iscsi_connection/connection* 2>/dev/null | head -1)
    [[ -n $conn && $(cat "$conn/persistent_address") == "$p" ]] || continue
    if (( $(cat "$s/recovery_tmo") > TMO )); then   # multipathd 可能已把它调得更短，那样就不动
      iscsiadm -m node -T "$TARGET" -p "$p" --logout >/dev/null
      iscsiadm -m node -T "$TARGET" -p "$p" --login  >/dev/null
      say "路径 $p 已重新登录（replacement_timeout=$TMO）"
    fi
  done
done
udevadm settle

# 4.3 multipath
PM=$(command -v dnf || command -v yum)
rpm -q device-mapper-multipath &>/dev/null || { $PM -y -q install device-mapper-multipath >/dev/null; say "已安装 device-mapper-multipath"; }
[[ -f /etc/multipath.conf ]] || mpathconf --enable --with_multipathd y --user_friendly_names y --find_multipaths y
systemctl enable --now multipathd >/dev/null 2>&1

# 4.4 按 LUN 顺序用 WWID 起别名（WWID 来自服务器，所有客户端一致）
udevadm settle
for i in $(seq 1 10); do (( $(ls /dev/disk/by-path/ip-"$SRV2":3260-iscsi-"$TARGET"-lun-* 2>/dev/null | wc -l) >= NLUN )) && break; sleep 1; done
read -ra AL <<< "$ALIASES"
mkdir -p /etc/multipath/conf.d
{
  echo "# 由 setup-iscsi-multipath.sh 生成：$TARGET"
  echo "multipaths {"
  for ((n=0; n<NLUN; n++)); do
    p=/dev/disk/by-path/ip-$SRV1:3260-iscsi-$TARGET-lun-$n
    [[ -e $p ]] || { echo "缺少 $p" >&2; exit 1; }
    wwid=$(udevadm info -q property -n "$p" | sed -n 's/^ID_SERIAL=//p')
    [[ -n $wwid ]] || { echo "读不到 lun-$n 的 WWID" >&2; exit 1; }
    multipath -a "$(readlink -f "$p")" >/dev/null 2>&1 || true     # 加入 wwids 白名单
    if [[ -n ${AL[n]:-} ]]; then
      printf '    multipath {\n        wwid %s\n        alias %s\n    }\n' "$wwid" "${AL[n]}"
    fi
  done
  echo "}"
} > /etc/multipath/conf.d/iscsi-aliases.conf.new
F=/etc/multipath/conf.d/iscsi-aliases.conf
if cmp -s "$F.new" "$F"; then
  rm -f "$F.new"
else
  mv "$F.new" "$F"
  multipathd reconfigure >/dev/null 2>&1 || systemctl restart multipathd
  say "已更新别名配置并重新加载 multipathd"
fi

# 4.5 校验：每个 LUN 都有 2 条 active 路径（路径检查器状态稳定需要几秒，最多等 30 秒）
check() {
  local quiet=$1 n p wwid name act size bad=0
  for ((n=0; n<NLUN; n++)); do
    p=/dev/disk/by-path/ip-$SRV1:3260-iscsi-$TARGET-lun-$n
    wwid=$(udevadm info -q property -n "$p" | sed -n 's/^ID_SERIAL=//p')
    # 用 multipathd 记录的状态统计（multipath -ll 会重新探测，路径会短暂显示 i/o pending）
    name=$(multipathd show maps raw format "%n %w" | awk -v w="$wwid" '$2==w{print $1}')
    act=$(multipathd show paths raw format "%m %t %T" | awk -v m="$name" '$1==m && $2=="active" && $3=="ready"' | wc -l)
    (( act == 2 )) || bad=1
    if [[ $quiet == no ]]; then
      size=$(lsblk -dno SIZE "/dev/mapper/$name" 2>/dev/null | tr -d ' ')
      printf '    /dev/mapper/%-8s %6s  lun-%d  active 路径: %s\n' "$name" "$size" "$n" "$act"
    fi
  done
  return $bad
}
for i in $(seq 1 15); do check yes && break; sleep 2; done
check no || { echo "有 LUN 不是 2 条 active 路径，请检查 multipath -ll" >&2; exit 1; }
say "$NLUN 个 LUN 均为 2 条 active 路径"
REMOTE
}

for ip in $CLIENT_IPS; do setup_client "$ip"; done

# ---------- 5. 故障切换测试 ----------
# 统计客户端上所有多路径设备的 active 路径数，并对每个设备做直接读
mp_status() {
  ssh_to "$1" "bash -s -- $(rargs "$TARGET")" <<'REMOTE'
set -euo pipefail
read_ok=yes
ok=$(multipathd show paths raw format "%t %T" | awk '$1=="active" && $2=="ready"' | wc -l)
for m in $(multipathd show maps raw format "%n"); do
  timeout 20 dd if="/dev/mapper/$m" of=/dev/null bs=1M count=4 iflag=direct status=none || read_ok=no
done
echo "$ok $read_ok"
REMOTE
}
if [[ $FAILOVER_TEST == yes ]]; then
  log "故障切换测试：断开服务器存储网卡 $SRV_IF ..."
  ssh_to "$SERVER_IP" "ip link set $(rargs "$SRV_IF") down"
  sleep $(( REPLACEMENT_TIMEOUT + 5 ))
  fail=0
  for ip in $CLIENT_IPS; do
    read -r act rd < <(mp_status "$ip")
    printf '    %-16s 断开后 active 路径: %-3s 读测试: %s\n' "$ip" "$act" "$rd"
    [[ $act == "$LUN_COUNT" && $rd == yes ]] || fail=1
  done
  log "恢复服务器存储网卡 ..."
  ssh_to "$SERVER_IP" "ip link set $(rargs "$SRV_IF") up && nmcli con up $(rargs "$STORAGE_NET") >/dev/null"
  want=$(( LUN_COUNT * 2 ))
  for ip in $CLIENT_IPS; do
    act=0
    for i in $(seq 1 30); do read -r act rd < <(mp_status "$ip"); (( act == want )) && break; sleep 3; done
    printf '    %-16s 恢复后 active 路径: %-3s 读测试: %s\n' "$ip" "$act" "$rd"
    (( act == want )) && [[ $rd == yes ]] || fail=1
  done
  (( fail == 0 )) || die "故障切换测试未通过"
  log "故障切换测试通过"
fi

echo
log "multipath 配置完成: $CLIENT_IPS"
echo "  路径 1 : $SERVER_IP:3260"
echo "  路径 2 : $SERVER_IP2:3260  (网络 $STORAGE_NET)"
echo "  客户端请使用 /dev/mapper/<别名> 访问共享盘，查看状态: multipath -ll"
