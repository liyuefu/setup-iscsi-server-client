#!/usr/bin/env bash
# ============================================================
# setup-iscsi-client.sh — 把 KVM 虚拟机配置成 iSCSI 客户端并登录共享存储
#
# 用法 (在 KVM 宿主机上运行，需能 ssh root@<IP> 免密登录服务器和客户端):
#   ./setup-iscsi-client.sh -c iscsi-client.conf                    # 按配置文件
#   ./setup-iscsi-client.sh -c iscsi-client.conf -i 192.168.122.127 # 命令行覆盖客户端 IP
#
# 配置项见 iscsi-client.conf。可重复执行：已登录的客户端只做检查。
# ============================================================
set -euo pipefail

log()  { echo -e "\e[32m[$(date +%T)]\e[0m $*"; }
warn() { echo -e "\e[33m[WARN]\e[0m $*" >&2; }
die()  { echo -e "\e[31m[ERROR]\e[0m $*" >&2; exit 1; }
trap 'echo -e "\e[31m[ERROR]\e[0m 第 $LINENO 行命令失败，配置中止" >&2' ERR
# ssh 会把参数拼成一行交给远端 shell 重新拆分，含空格的参数必须先转义
rargs() { printf '%q ' "$@"; }
usage() { sed -n '3,9p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }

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

: "${SERVER_IP:=}" "${CLIENT_IPS:=}" "${TARGET_IQN:=}" "${INITIATOR_IQN:=}"
: "${ADD_ACL:=yes}" "${AUTO_LOGIN:=yes}" "${DVD_ISO:=}" "${ISO_DIR:=/work/software/linuxiso}"
VIRSH="virsh -c qemu:///system"
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10)

[[ -n $SERVER_IP  ]] || die "SERVER_IP 未设置"
[[ -n $CLIENT_IPS ]] || die "CLIENT_IPS 未设置"
[[ $ADD_ACL == yes || $ADD_ACL == no ]]       || die "ADD_ACL 只能是 yes 或 no"
[[ $AUTO_LOGIN == yes || $AUTO_LOGIN == no ]] || die "AUTO_LOGIN 只能是 yes 或 no"

ssh_srv() { ssh "${SSH_OPTS[@]}" "root@$SERVER_IP" "$@"; }
ssh_srv true 2>/dev/null || die "无法免密登录服务器 root@$SERVER_IP，请先执行: ssh-copy-id root@$SERVER_IP"

# ---------- 2. 从服务器读取 target 信息 ----------
ssh_srv 'command -v targetcli >/dev/null' || die "服务器 $SERVER_IP 上没有 targetcli，请先运行 setup-iscsi-server.sh"
if [[ -z $TARGET_IQN ]]; then
  mapfile -t tgts < <(ssh_srv 'ls /sys/kernel/config/target/iscsi/ 2>/dev/null | grep "^iqn\."')
  (( ${#tgts[@]} == 1 )) || die "服务器上有 ${#tgts[@]} 个 target，请在配置文件中设置 TARGET_IQN"
  TARGET_IQN=${tgts[0]}
fi
TPG="/sys/kernel/config/target/iscsi/$TARGET_IQN/tpgt_1"
ssh_srv "test -d $(rargs "$TPG")" || die "服务器上不存在 target $TARGET_IQN"
mapfile -t SRV_ACLS < <(ssh_srv "ls $(rargs "$TPG/acls")")
LUN_COUNT=$(ssh_srv "ls $(rargs "$TPG/lun") | wc -l")
log "服务器 $SERVER_IP  target: $TARGET_IQN  LUN 数: $LUN_COUNT  ACL: ${SRV_ACLS[*]:-无}"

# 每台客户端必须用不同的 IQN：同名客户端会被服务器当成同一台，互相踢下线、反复重连
read -ra IPS <<<"$CLIENT_IPS"
[[ -z $INITIATOR_IQN || ${#IPS[@]} == 1 ]] || die "INITIATOR_IQN 只能在配置单台客户端时指定，多台请留空（按主机名自动生成）"

# 确保服务器上有该 IQN 的 ACL；如果它正被另一台客户端使用则退出
ensure_acl() {   # $1=IQN  $2=客户端当前的 InitiatorName
  if ssh_srv "test -d $(rargs "$TPG/acls/$1")"; then
    if [[ $1 != "$2" ]] && ! ssh_srv "grep -q '^No active iSCSI Session' $(rargs "$TPG/acls/$1/info")"; then
      die "$1 正被另一台客户端使用，请检查主机名是否重复，或用 INITIATOR_IQN 指定其他名称"
    fi
  else
    [[ $ADD_ACL == yes ]] || die "服务器 ACL 中没有 $1（可设置 ADD_ACL=yes 自动添加）"
    log "服务器添加 ACL: $1"
    ssh_srv "targetcli $(rargs "/iscsi/$TARGET_IQN/tpg1/acls") create $(rargs "$1") >/dev/null && targetcli saveconfig >/dev/null"
  fi
}
declare -A USED_IQN=()

# ---------- 3. 逐个配置客户端 ----------
setup_client() {
  local CIP=$1 VM="" OS_ID OS_VER HN NEED_DVD=no ISO=$DVD_ISO INIT CUR
  local SSHC=(ssh "${SSH_OPTS[@]}" "root@$CIP")
  "${SSHC[@]}" true 2>/dev/null || die "无法免密登录客户端 root@$CIP，请先执行: ssh-copy-id root@$CIP"
  read -r OS_ID OS_VER HN < <("${SSHC[@]}" '. /etc/os-release; echo "$ID $VERSION_ID $(hostname -s)"')
  log "客户端 $CIP ($HN, $OS_ID $OS_VER)"
  INIT=${INITIATOR_IQN:-${TARGET_IQN%:*}:${HN,,}}
  [[ -n $INITIATOR_IQN || ( -n $HN && $HN != localhost ) ]] || die "客户端 $CIP 的主机名是 ${HN:-空}，请先设置主机名或指定 INITIATOR_IQN"
  [[ -z ${USED_IQN[$INIT]:-} ]] || die "$CIP 和 ${USED_IQN[$INIT]} 的主机名相同（$HN），会生成相同的 IQN，请先改主机名"
  USED_IQN[$INIT]=$CIP
  CUR=$("${SSHC[@]}" "sed -n 's/^InitiatorName=//p' /etc/iscsi/initiatorname.iscsi 2>/dev/null || true")
  ensure_acl "$INIT" "$CUR"

  # 3.1 软件源：没有 iscsiadm 且没有可用源时，给虚拟机挂安装 DVD
  "${SSHC[@]}" 'rpm -q iscsi-initiator-utils &>/dev/null || dnf -q repolist 2>/dev/null | grep -q .' || NEED_DVD=yes
  if [[ $NEED_DVD == yes ]]; then
    for d in $($VIRSH list --name); do
      for src in lease agent arp; do
        if $VIRSH domifaddr "$d" --source "$src" 2>/dev/null | grep -F " $CIP/" >/dev/null; then VM=$d; break 2; fi
      done
    done
    [[ -n $VM ]] || die "客户端 $CIP 没有软件源，且找不到对应虚拟机来挂载 DVD"
    if [[ -z $ISO ]]; then
      local major=${OS_VER%%.*} minor=${OS_VER#*.}; [[ $minor == "$OS_VER" ]] && minor=0
      case $OS_ID in
        rhel) ISO="$ISO_DIR/rhel-${OS_VER}-x86_64-dvd.iso" ;;
        ol)   ISO="$ISO_DIR/OracleLinux-R${major}-U${minor}-x86_64-dvd.iso" ;;
        *)    die "无法自动匹配 $OS_ID $OS_VER 的 DVD，请在配置文件中设置 DVD_ISO" ;;
      esac
    fi
    [[ -f $ISO ]] || die "DVD 不存在: $ISO（可在配置文件中设置 DVD_ISO）"
    local CDROM
    CDROM=$($VIRSH domblklist "$VM" --details | awk '!f && $2=="cdrom"{print $3; f=1}')
    [[ -n $CDROM ]] || die "虚拟机 $VM 没有光驱，无法挂载 DVD"
    log "  $VM 光驱 $CDROM 换成 $(basename "$ISO") 作为本地源"
    $VIRSH change-media "$VM" "$CDROM" "$ISO" --update --live --config >/dev/null
    sleep 2
  fi

  # 3.2 远程配置 initiator 并登录
  "${SSHC[@]}" "bash -s -- $(rargs "$NEED_DVD" "$SERVER_IP" "$TARGET_IQN" "$INIT" "$AUTO_LOGIN" "$LUN_COUNT")" <<'REMOTE'
set -euo pipefail
NEED_DVD=$1 SRV=$2 TARGET=$3 INIT=$4 AUTO=$5 NLUN=$6
say() { echo "    [$(hostname -s)] $*"; }

if [[ $NEED_DVD == yes ]]; then
  mkdir -p /mnt/dvd
  grep -q ' /mnt/dvd ' /etc/fstab || echo "/dev/sr0 /mnt/dvd iso9660 ro,nofail 0 0" >> /etc/fstab
  mountpoint -q /mnt/dvd && umount /mnt/dvd
  mount /mnt/dvd
  if [[ -d /mnt/dvd/BaseOS ]]; then
    printf '[dvd-BaseOS]\nname=DVD BaseOS\nbaseurl=file:///mnt/dvd/BaseOS\ngpgcheck=0\nenabled=1\n[dvd-AppStream]\nname=DVD AppStream\nbaseurl=file:///mnt/dvd/AppStream\ngpgcheck=0\nenabled=1\n' > /etc/yum.repos.d/dvd.repo
  else
    printf '[dvd]\nname=DVD\nbaseurl=file:///mnt/dvd\ngpgcheck=0\nenabled=1\n' > /etc/yum.repos.d/dvd.repo
  fi
  say "已配置本地 DVD 源"
fi

PM=$(command -v dnf || command -v yum)
rpm -q iscsi-initiator-utils &>/dev/null || { $PM -y -q install iscsi-initiator-utils >/dev/null; say "已安装 iscsi-initiator-utils"; }

# InitiatorName 改变时先登出该 target 的全部会话（所有路径），否则新名字不生效
RELOGIN=no
CUR=$(sed -n 's/^InitiatorName=//p' /etc/iscsi/initiatorname.iscsi 2>/dev/null || true)
if [[ $CUR != "$INIT" ]]; then
  if iscsiadm -m session 2>/dev/null | grep -qF "$TARGET"; then
    maps=()     # 先检查全部共享盘，都没在使用才动手
    for p in /dev/disk/by-path/ip-*-iscsi-"$TARGET"-lun-*; do
      [[ -b $p ]] || continue
      dev=$(readlink -f "$p"); mp=""
      for h in /sys/block/"${dev#/dev/}"/holders/dm-*; do [[ -e $h ]] && mp=$(cat "$h/dm/name"); done
      if [[ -n $mp ]]; then
        [[ $(dmsetup info -c --noheadings -o open "$mp" | tr -d ' ') == 0 ]] || { echo "共享盘 $mp 正在使用，不能修改 InitiatorName" >&2; exit 1; }
        [[ " ${maps[*]} " == *" $mp "* ]] || maps+=("$mp")
      elif [[ -n $(lsblk -nro MOUNTPOINT "$dev" | tr -d '\n') ]] || { command -v fuser >/dev/null && fuser -s "$dev"; }; then
        echo "共享盘 $dev 正在使用，不能修改 InitiatorName" >&2; exit 1
      fi
    done
    for mp in "${maps[@]}"; do multipath -f "$mp"; done
    iscsiadm -m node -T "$TARGET" --logout >/dev/null
    RELOGIN=yes
  fi
  [[ -f /etc/iscsi/initiatorname.iscsi ]] && cp -n /etc/iscsi/initiatorname.iscsi /etc/iscsi/initiatorname.iscsi.orig
  echo "InitiatorName=$INIT" > /etc/iscsi/initiatorname.iscsi
  say "InitiatorName: ${CUR:-无} -> $INIT"
fi
systemctl enable iscsid >/dev/null 2>&1
systemctl restart iscsid
[[ $RELOGIN == no ]] || { iscsiadm -m node -T "$TARGET" --login >/dev/null; say "已用新名称重新登录全部路径"; }

if iscsiadm -m session 2>/dev/null | grep -qF "$SRV:3260,1 $TARGET"; then
  say "已登录，跳过"
else
  iscsiadm -m discovery -t st -p "$SRV" >/dev/null
  iscsiadm -m node -T "$TARGET" -p "$SRV" --login >/dev/null
  say "登录 $TARGET 成功"
fi

if [[ $AUTO == yes ]]; then
  iscsiadm -m node -T "$TARGET" -p "$SRV" -o update -n node.startup -v automatic
  systemctl enable iscsi >/dev/null 2>&1 || true
  say "已设置开机自动登录"
fi

# 校验：等待设备出现，并对每个 LUN 做只读测试（不写数据，避免破坏共享盘）
prefix="/dev/disk/by-path/ip-$SRV:3260-iscsi-$TARGET-lun-"
udevadm settle
for i in $(seq 1 10); do (( $(ls ${prefix}* 2>/dev/null | wc -l) >= NLUN )) && break; sleep 1; done
got=0
for p in $(ls ${prefix}* 2>/dev/null | sort -V); do
  dev=$(readlink -f "$p")
  dd if="$p" of=/dev/null bs=1M count=1 iflag=direct status=none
  printf '    %-6s %6s  %s\n' "${dev#/dev/}" "$(lsblk -dno SIZE "$dev" | tr -d ' ')" "$p"
  got=$((got+1))
done
(( got == NLUN )) || { echo "只看到 $got 个 LUN，服务器上有 $NLUN 个" >&2; exit 1; }
say "$got 个 LUN 均可读"
REMOTE
}

for ip in $CLIENT_IPS; do setup_client "$ip"; done

echo
log "iSCSI 客户端配置完成: $CLIENT_IPS"
echo "  Target    : $TARGET_IQN @ $SERVER_IP:3260"
for q in "${!USED_IQN[@]}"; do echo "  Initiator : ${USED_IQN[$q]}  $q"; done
echo "  请使用 /dev/disk/by-path/ 下的固定路径访问共享盘（sdX 盘符重启后可能变化）"
