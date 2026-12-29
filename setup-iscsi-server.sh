#!/usr/bin/env bash
# ============================================================
# setup-iscsi-server.sh — 把一台 KVM 虚拟机自动搭建成 iSCSI 共享存储服务器
#
# 用法 (在 KVM 宿主机上运行，需能 ssh root@<IP> 免密登录):
#   ./setup-iscsi-server.sh -c iscsi.conf                       # 按配置文件搭建
#   ./setup-iscsi-server.sh -c iscsi.conf -i 192.168.122.111    # 命令行覆盖 IP
#   ./setup-iscsi-server.sh -c iscsi.conf -s 200G               # 命令行覆盖共享盘大小
#
# 配置项见 iscsi.conf
# ============================================================
set -euo pipefail

log()  { echo -e "\e[32m[$(date +%T)]\e[0m $*"; }
warn() { echo -e "\e[33m[WARN]\e[0m $*" >&2; }
die()  { echo -e "\e[31m[ERROR]\e[0m $*" >&2; exit 1; }
trap 'echo -e "\e[31m[ERROR]\e[0m 第 $LINENO 行命令失败，搭建中止" >&2' ERR
# ssh 会把参数拼成一行交给远端 shell 重新拆分，含空格的参数必须先转义
rargs() { printf '%q ' "$@"; }
usage() { sed -n '3,9p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }

# ---------- 1. 解析参数并加载配置 ----------
CONF=""; OPT_IP=""; OPT_SIZE=""
while getopts "c:i:s:h" opt; do
  case $opt in
    c) CONF=$OPTARG ;;  i) OPT_IP=$OPTARG ;;  s) OPT_SIZE=$OPTARG ;;  *) usage ;;
  esac
done
[[ -n $CONF ]] || usage
[[ -f $CONF ]] || die "配置文件不存在: $CONF"
# shellcheck source=/dev/null
source "$CONF"

# 命令行参数优先于配置文件
[[ -n $OPT_IP   ]] && SERVER_IP=$OPT_IP
[[ -n $OPT_SIZE ]] && SHARE_SIZE=$OPT_SIZE

# 未设置的项给默认值（SMALL_LUNS 允许显式设为空）
: "${SERVER_IP:=}" "${SHARE_SIZE:=}" "${DATA_LUN_COUNT:=2}" "${CLIENT_IQNS:=}"
: "${VM_NAME:=}" "${DVD_ISO:=}" "${ISO_DIR:=/work/software/linuxiso}" "${LOOPBACK_TEST:=yes}"
[[ -v SMALL_LUNS ]] || SMALL_LUNS="1G 1G 1G"

IP=$SERVER_IP; SIZE=$SHARE_SIZE; OCR_LUNS=$SMALL_LUNS; DATA_LUNS=$DATA_LUN_COUNT
ACLS=$CLIENT_IQNS; VM=$VM_NAME; ISO=$DVD_ISO; TEST=$LOOPBACK_TEST
VIRSH="virsh -c qemu:///system"

[[ -n $IP   ]] || die "SERVER_IP 未设置"
[[ -n $SIZE ]] || die "SHARE_SIZE 未设置"
[[ $IP =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "SERVER_IP 格式不对: $IP"
[[ $DATA_LUNS =~ ^[0-9]+$ ]] || die "DATA_LUN_COUNT 必须是数字"
[[ $TEST == yes || $TEST == no ]] || die "LOOPBACK_TEST 只能是 yes 或 no"

# 把 1G / 512M / 1T 换算成 MiB，用于容量校验
to_mib() {
  local v=${1^^}
  [[ $v =~ ^([0-9]+)([MGT])B?$ ]] || die "大小格式不对: $1（例如 100G、1T）"
  case ${BASH_REMATCH[2]} in
    M) echo "${BASH_REMATCH[1]}" ;;
    G) echo $(( BASH_REMATCH[1] * 1024 )) ;;
    T) echo $(( BASH_REMATCH[1] * 1024 * 1024 )) ;;
  esac
}
TOTAL_MIB=$(to_mib "$SIZE")
OCR_MIB=0; for s in $OCR_LUNS; do OCR_MIB=$(( OCR_MIB + $(to_mib "$s") )); done
# LVM 元数据占少量空间，数据 LUN 至少各留 1G
(( TOTAL_MIB - 8 - OCR_MIB >= DATA_LUNS * 1024 )) \
  || die "容量不够：$SIZE 放不下小 LUN [$OCR_LUNS] + $DATA_LUNS 个数据 LUN"
(( DATA_LUNS > 0 )) || [[ -n $OCR_LUNS ]] || die "没有任何 LUN"

SSH=(ssh -o BatchMode=yes -o ConnectTimeout=10 "root@$IP")
"${SSH[@]}" true 2>/dev/null || die "无法免密登录 root@$IP，请先执行: ssh-copy-id root@$IP"

# ---------- 2. 根据 IP 找到虚拟机 ----------
if [[ -z $VM ]]; then
  for d in $($VIRSH list --name); do
    for src in lease agent arp; do
      if $VIRSH domifaddr "$d" --source "$src" 2>/dev/null | grep -F " $IP/" >/dev/null; then VM=$d; break 2; fi
    done
  done
  [[ -n $VM ]] || die "找不到 IP 为 $IP 的运行中虚拟机，请在配置文件中设置 VM_NAME"
fi
$VIRSH dominfo "$VM" &>/dev/null || die "虚拟机不存在: $VM"
log "目标虚拟机: $VM ($IP)"

# ---------- 3. 虚拟机内预检查（在改动宿主机之前） ----------
read -r OS_ID OS_VER HOSTNAME_ < <("${SSH[@]}" '. /etc/os-release; echo "$ID $VERSION_ID $(hostname -s)"')
log "系统: $OS_ID $OS_VER，主机名: $HOSTNAME_"
"${SSH[@]}" 'vgs vg_storage &>/dev/null' && die "虚拟机里已存在卷组 vg_storage，看起来已经搭建过，退出"
"${SSH[@]}" 'command -v targetcli &>/dev/null && targetcli ls /iscsi 2>/dev/null | grep -q "iqn\."' \
  && die "虚拟机里已存在 iSCSI target 配置，退出"

TARGET_IQN="iqn.$(date +%Y-%m).local.${HOSTNAME_}:storage"
# 不建共用的客户端 ACL：每台客户端必须用不同的 IQN，由 setup-iscsi-client.sh 按主机名添加
TEST_IQN="${TARGET_IQN%:*}:loopback-test"   # 环回测试专用，测完删除

# ---------- 4. 软件源：没有可用源时挂载安装 DVD ----------
NEED_DVD=no
"${SSH[@]}" 'rpm -q targetcli &>/dev/null || dnf -q repolist 2>/dev/null | grep -q .' || NEED_DVD=yes
if [[ $NEED_DVD == yes ]]; then
  if [[ -z $ISO ]]; then
    major=${OS_VER%%.*}; minor=${OS_VER#*.}; [[ $minor == "$OS_VER" ]] && minor=0
    case $OS_ID in
      rhel) ISO="$ISO_DIR/rhel-${OS_VER}-x86_64-dvd.iso" ;;
      ol)   ISO="$ISO_DIR/OracleLinux-R${major}-U${minor}-x86_64-dvd.iso" ;;
      *)    die "无法自动匹配 $OS_ID $OS_VER 的 DVD，请在配置文件中设置 DVD_ISO" ;;
    esac
  fi
  [[ -f $ISO ]] || die "DVD 不存在: $ISO（可在配置文件中设置 DVD_ISO）"
  CDROM=$($VIRSH domblklist "$VM" --details | awk '!f && $2=="cdrom"{print $3; f=1}')
  [[ -n $CDROM ]] || die "虚拟机 $VM 没有光驱，无法挂载 DVD；请先关机添加光驱或配置网络源"
  log "光驱 $CDROM 换成 $(basename "$ISO") 作为本地源"
  $VIRSH change-media "$VM" "$CDROM" "$ISO" --update --live --config >/dev/null
  sleep 2
fi

# ---------- 5. 添加共享数据盘 ----------
DISK_DIR=$(dirname "$($VIRSH domblklist "$VM" --details | awk '!f && $2=="disk"{print $4; f=1}')")
DISK="$DISK_DIR/${VM}-iscsi01.qcow2"
[[ -e $DISK ]] && die "磁盘文件已存在: $DISK"
used=$($VIRSH domblklist "$VM" | awk '{print $1}')
DEV=""
for l in {b..z}; do grep -qx "vd$l" <<<"$used" || { DEV="vd$l"; break; }; done
[[ -n $DEV ]] || die "没有空闲的 virtio 盘符"
SERIAL="iscsi-data01"

log "创建 $SIZE 数据盘 $DISK 并热插到 $VM:$DEV"
qemu-img create -q -f qcow2 "$DISK" "$SIZE"
$VIRSH attach-disk "$VM" "$DISK" "$DEV" --driver qemu --subdriver qcow2 \
  --targetbus virtio --serial "$SERIAL" --persistent >/dev/null

# ---------- 6. 虚拟机内配置 LVM + targetcli ----------
log "远程配置 LVM 与 iSCSI target ..."
"${SSH[@]}" "bash -s -- $(rargs "$NEED_DVD" "$SERIAL" "$TARGET_IQN" "$IP" "$DATA_LUNS" "$OCR_LUNS" "$ACLS")" <<'REMOTE'
set -euo pipefail
NEED_DVD=$1 SERIAL=$2 TARGET=$3 IP=$4 DATA_LUNS=$5 OCR_LUNS=$6 ACLS=$7
say() { echo "    [$(hostname -s)] $*"; }

# 6.1 本地 DVD 源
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
$PM -y -q install targetcli lvm2 >/dev/null
say "已安装 targetcli"

# 6.2 找到新盘（按 serial）
DEV=""
for i in $(seq 1 20); do
  [[ -e /dev/disk/by-id/virtio-$SERIAL ]] && { DEV=$(readlink -f /dev/disk/by-id/virtio-$SERIAL); break; }
  sleep 1
done
[[ -n $DEV ]] || { echo "找不到新加的数据盘 (serial=$SERIAL)" >&2; exit 1; }
say "数据盘: $DEV"

# 6.3 LVM
pvcreate -q -y "$DEV"; vgcreate -q vg_storage "$DEV"
n=0
for s in $OCR_LUNS; do n=$((n+1)); lvcreate -q -y -L "$s" -n "lv_lun$n" vg_storage; done
for ((i=DATA_LUNS; i>=1; i--)); do       # 剩余空间平均分：依次取 1/i 的剩余
  n=$((n+1)); lvcreate -q -y -l "$((100 / i))%FREE" -n "lv_lun$n" vg_storage
done
say "已创建 $n 个 LV"

# 6.4 targetcli
systemctl enable --now target >/dev/null 2>&1
targetcli /iscsi create "$TARGET" >/dev/null
TPG=/iscsi/$TARGET/tpg1
for ((i=1; i<=n; i++)); do
  targetcli /backstores/block create "disk$i" "/dev/vg_storage/lv_lun$i" >/dev/null
  targetcli "$TPG/luns" create "/backstores/block/disk$i" >/dev/null
done
for a in $ACLS; do targetcli "$TPG/acls" create "$a" >/dev/null; done
targetcli "$TPG/portals" delete 0.0.0.0 3260 >/dev/null 2>&1 || true
targetcli "$TPG/portals" create "$IP" 3260 >/dev/null
targetcli saveconfig >/dev/null
say "iSCSI target 已配置并保存"

# 6.5 防火墙
if systemctl is-active --quiet firewalld; then
  firewall-cmd -q --permanent --add-service=iscsi-target && firewall-cmd -q --reload
  say "firewalld 已放行 3260/tcp"
fi
ss -lnt | grep -q "$IP:3260" || { echo "3260 端口未监听" >&2; exit 1; }
REMOTE

# ---------- 7. 环回登录测试 ----------
if [[ $TEST == yes ]]; then
  log "环回登录测试 ..."
  "${SSH[@]}" "bash -s -- $(rargs "$TARGET_IQN" "$IP" "$TEST_IQN")" <<'REMOTE'
set -euo pipefail
TARGET=$1 IP=$2 CLIENT=$3
targetcli "/iscsi/$TARGET/tpg1/acls" create "$CLIENT" >/dev/null
trap 'targetcli "/iscsi/$TARGET/tpg1/acls" delete "$CLIENT" >/dev/null; targetcli saveconfig >/dev/null' EXIT
had_pkg=no; rpm -q iscsi-initiator-utils &>/dev/null && had_pkg=yes
[[ -f /etc/iscsi/initiatorname.iscsi ]] && cp /etc/iscsi/initiatorname.iscsi /root/.initiatorname.bak
PM=$(command -v dnf || command -v yum)
$PM -y -q install iscsi-initiator-utils >/dev/null
echo "InitiatorName=$CLIENT" > /etc/iscsi/initiatorname.iscsi
systemctl restart iscsid
rc=0
iscsiadm -m discovery -t st -p "$IP" >/dev/null
iscsiadm -m node -T "$TARGET" -p "$IP" --login >/dev/null
sleep 2
lsblk -S -n -o NAME,SIZE,MODEL,TRAN | awk '$4=="iscsi"{printf "    %-5s %6s %s\n",$1,$2,$3}' | sort -k3 || rc=1
iscsiadm -m node -T "$TARGET" -p "$IP" --logout >/dev/null || rc=1
iscsiadm -m node -o delete >/dev/null 2>&1 || true
iscsiadm -m discoverydb -t st -p "$IP" -o delete >/dev/null 2>&1 || true
if [[ -f /root/.initiatorname.bak ]]; then mv /root/.initiatorname.bak /etc/iscsi/initiatorname.iscsi; fi
if [[ $had_pkg == no ]]; then
  systemctl stop iscsid iscsid.socket 2>/dev/null || true
  $PM -y -q remove iscsi-initiator-utils >/dev/null; rm -rf /etc/iscsi
fi
exit $rc
REMOTE
fi

# ---------- 8. 汇总 ----------
echo
log "iSCSI 共享存储服务器搭建完成"
"${SSH[@]}" 'lvs --noheadings -o lv_name,lv_size vg_storage' | sed 's/^ */    /'
cat <<EOF
  Target IQN : $TARGET_IQN
  Portal     : $IP:3260
  ACL        : ${ACLS:-无（由 setup-iscsi-client.sh 按主机名自动添加）}
  数据盘文件 : $DISK

  客户端接入（推荐，在宿主机上执行）:
    ./setup-iscsi-client.sh -c iscsi-client.conf

  手工接入（每台客户端的 IQN 必须不同）:
    ssh root@$IP "targetcli /iscsi/$TARGET_IQN/tpg1/acls create ${TARGET_IQN%:*}:<主机名> && targetcli saveconfig"
    dnf -y install iscsi-initiator-utils
    echo "InitiatorName=${TARGET_IQN%:*}:<主机名>" > /etc/iscsi/initiatorname.iscsi
    systemctl restart iscsid
    iscsiadm -m discovery -t st -p $IP
    iscsiadm -m node -T $TARGET_IQN -p $IP --login
EOF
