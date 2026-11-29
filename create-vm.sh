#!/usr/bin/env bash
# ============================================================
# create-vm.sh — 基于 Oracle Linux KVM 模板 (qcow2) 创建虚拟机
#
# 用法:
#   sudo ./create-vm.sh -c vm.conf              # 按配置文件创建
#   sudo ./create-vm.sh -c vm.conf -n ol9vm2    # 同一配置再建一台，只换名字
#   sudo ./create-vm.sh -c vm.conf -n ol9vm2 -i 192.168.122.52/24
#   sudo ./create-vm.sh -c vm.conf -d           # 删除配置中的虚拟机及其磁盘
# ============================================================
set -euo pipefail

log()  { echo -e "\e[32m[$(date +%T)]\e[0m $*"; }
warn() { echo -e "\e[33m[WARN]\e[0m $*" >&2; }
die()  { echo -e "\e[31m[ERROR]\e[0m $*" >&2; exit 1; }

usage() { sed -n '3,10p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }

# ---------- 1. 解析参数并加载配置 ----------
CONF="" ; OPT_NAME="" ; OPT_IP="" ; DELETE="no"
while getopts "c:n:i:dh" opt; do
  case $opt in
    c) CONF=$OPTARG ;;
    n) OPT_NAME=$OPTARG ;;
    i) OPT_IP=$OPTARG ;;
    d) DELETE="yes" ;;
    *) usage ;;
  esac
done
[[ -n $CONF ]] || usage
[[ -f $CONF ]] || die "配置文件不存在: $CONF"
# shellcheck source=/dev/null
source "$CONF"

# 命令行参数优先于配置文件
[[ -n $OPT_NAME ]] && VM_NAME=$OPT_NAME
[[ -n $OPT_IP   ]] && IP_ADDR=$OPT_IP

# 未设置的项给默认值
: "${IMAGE_DIR:=/var/lib/libvirt/images}" "${DISK_MODE:=overlay}" "${DISK_SIZE:=20G}"
: "${MEMORY:=2048}" "${VCPUS:=2}" "${OS_VARIANT:=ol9.0}" "${NETWORK:=network=default}"
: "${AUTOSTART:=no}" "${CI_USER:=cloud-user}" "${CI_PASSWORD:=}" "${SSH_PUBKEY_FILE:=}"
: "${TIMEZONE:=UTC}" "${IP_ADDR:=}" "${GATEWAY:=}" "${DNS_SERVERS:=}"
: "${PACKAGES:=}" "${RUNCMD:=}" "${WAIT_IP_TIMEOUT:=180}"
[[ -n ${VM_NAME:-} ]] || die "VM_NAME 未设置"

DISK="$IMAGE_DIR/${VM_NAME}.qcow2"
CI_ISO="$IMAGE_DIR/${VM_NAME}-cidata.iso"

[[ $EUID -eq 0 ]] || die "请用 root 或 sudo 运行"

# ---------- 删除模式 ----------
if [[ $DELETE == yes ]]; then
  read -rp "确认删除虚拟机 $VM_NAME 及磁盘 $DISK ? [y/N] " ans
  [[ $ans == [yY] ]] || exit 0
  virsh destroy "$VM_NAME" &>/dev/null || true
  virsh undefine "$VM_NAME" --nvram &>/dev/null || virsh undefine "$VM_NAME" || true
  rm -f "$DISK" "$CI_ISO"
  log "已删除 $VM_NAME"
  exit 0
fi

# ---------- 2. 环境检查 ----------
for c in virsh virt-install qemu-img; do
  command -v "$c" &>/dev/null || die "缺少命令 $c，请先: dnf install -y qemu-kvm libvirt virt-install"
done
# 生成 ISO 的工具三选一
if   command -v genisoimage &>/dev/null; then MKISO=(genisoimage)
elif command -v mkisofs     &>/dev/null; then MKISO=(mkisofs)
elif command -v xorriso     &>/dev/null; then MKISO=(xorriso -as mkisofs)
else die "缺少 ISO 工具，请先: dnf install -y genisoimage (或 xorriso)"
fi

systemctl is-active --quiet libvirtd || systemctl is-active --quiet virtqemud \
  || { log "启动 libvirtd"; systemctl enable --now libvirtd; }

[[ -f $TEMPLATE ]]                 || die "模板不存在: $TEMPLATE"
virsh dominfo "$VM_NAME" &>/dev/null && die "虚拟机 $VM_NAME 已存在"
[[ -e $DISK ]]                     && die "磁盘已存在: $DISK"
mkdir -p "$IMAGE_DIR"

# os-variant 不被本机 osinfo 识别时回退，避免 virt-install 报错
if command -v osinfo-query &>/dev/null && \
   ! osinfo-query os --fields=short-id | grep -qw "$OS_VARIANT"; then
  warn "os-variant '$OS_VARIANT' 不可识别，改用 linux2022"
  OS_VARIANT="linux2022"
fi

# ---------- 3. 创建虚拟机磁盘 ----------
case $DISK_MODE in
  overlay)
    # 以模板为只读 backing file，只记录差异数据
    log "创建 overlay 磁盘 $DISK (backing: $(basename "$TEMPLATE"))"
    qemu-img create -q -f qcow2 -F qcow2 -b "$TEMPLATE" "$DISK" "$DISK_SIZE" ;;
  copy)
    # 解压成独立的 qcow2，再扩容
    log "转换模板为独立磁盘 $DISK（需要一点时间）"
    qemu-img convert -p -O qcow2 "$TEMPLATE" "$DISK"
    qemu-img resize -q "$DISK" "$DISK_SIZE" ;;
  *) die "DISK_MODE 只能是 overlay 或 copy" ;;
esac
chown qemu:qemu "$DISK" 2>/dev/null || true

# ---------- 4. 生成 cloud-init 配置 ----------
CI_DIR=$(mktemp -d)
trap 'rm -rf "$CI_DIR"' EXIT

# meta-data：instance-id 变化会让 cloud-init 重新初始化
cat > "$CI_DIR/meta-data" <<EOF
instance-id: ${VM_NAME}-$(date +%s)
local-hostname: ${VM_NAME}
EOF

# user-data：账号、密码、公钥、时区、软件包、命令
{
  echo "#cloud-config"
  echo "hostname: ${VM_NAME}"
  echo "timezone: ${TIMEZONE}"
  echo "system_info:"
  echo "  default_user:"
  echo "    name: ${CI_USER}"
  if [[ -n $CI_PASSWORD ]]; then
    echo "password: '${CI_PASSWORD}'"
    echo "chpasswd: { expire: False }"
    echo "ssh_pwauth: True"
  else
    echo "ssh_pwauth: False"
  fi
  if [[ -n $SSH_PUBKEY_FILE && -f $SSH_PUBKEY_FILE ]]; then
    echo "ssh_authorized_keys:"
    while read -r key; do [[ -n $key ]] && echo "  - ${key}"; done < "$SSH_PUBKEY_FILE"
  elif [[ -z $CI_PASSWORD ]]; then
    die "既没有密码也没有 SSH 公钥，虚拟机将无法登录"
  fi
  # 首次启动扩展根分区（模板默认已开启，这里显式声明）
  echo "growpart: { mode: auto, devices: ['/'] }"
  if [[ -n $PACKAGES ]]; then
    echo "packages:"
    for p in $PACKAGES; do echo "  - $p"; done
  fi
  if [[ -n $RUNCMD ]]; then
    echo "runcmd:"
    echo "  - [ bash, -c, \"$(printf '%s' "$RUNCMD" | sed 's/"/\\"/g')\" ]"
  fi
} > "$CI_DIR/user-data"

# network-config：配置了 IP_ADDR 才写静态 IP，否则 DHCP
ISO_FILES=("$CI_DIR/user-data" "$CI_DIR/meta-data")
if [[ -n $IP_ADDR ]]; then
  {
    echo "version: 2"
    echo "ethernets:"
    echo "  primary:"
    echo "    match: { name: 'e*' }"          # 匹配第一块网卡 (eth0/enp1s0 等)
    echo "    dhcp4: false"
    echo "    addresses: [ ${IP_ADDR} ]"
    [[ -n $GATEWAY ]] && echo "    gateway4: ${GATEWAY}"
    if [[ -n $DNS_SERVERS ]]; then
      echo "    nameservers:"
      echo "      addresses: [ $(echo "$DNS_SERVERS" | sed 's/ \+/, /g') ]"
    fi
  } > "$CI_DIR/network-config"
  ISO_FILES+=("$CI_DIR/network-config")
fi

# 打包为卷标 cidata 的 ISO（NoCloud 数据源）
log "生成 cloud-init ISO $CI_ISO"
"${MKISO[@]}" -quiet -output "$CI_ISO" -volid cidata -joliet -rock "${ISO_FILES[@]}"

# ---------- 5. 导入并启动虚拟机 ----------
log "创建虚拟机 $VM_NAME (${VCPUS} vCPU / ${MEMORY} MiB / ${DISK_SIZE})"
virt-install \
  --name "$VM_NAME" \
  --memory "$MEMORY" --vcpus "$VCPUS" \
  --cpu host-passthrough \
  --os-variant "$OS_VARIANT" \
  --import \
  --disk "path=$DISK,bus=virtio,format=qcow2" \
  --disk "path=$CI_ISO,device=cdrom" \
  --network "$NETWORK,model=virtio" \
  --graphics none --console pty,target_type=serial \
  --noautoconsole

[[ $AUTOSTART == yes ]] && virsh autostart "$VM_NAME" >/dev/null

# ---------- 6. 等待 IP 并输出登录信息 ----------
VM_IP=""
if [[ -n $IP_ADDR ]]; then
  VM_IP=${IP_ADDR%/*}
elif (( WAIT_IP_TIMEOUT > 0 )); then
  log "等待虚拟机获取 IP（最长 ${WAIT_IP_TIMEOUT}s）..."
  for ((t=0; t<WAIT_IP_TIMEOUT; t+=5)); do
    VM_IP=$(virsh domifaddr "$VM_NAME" 2>/dev/null | awk '/ipv4/{split($4,a,"/");print a[1];exit}')
    [[ -n $VM_IP ]] && break
    sleep 5
  done
fi

echo
log "虚拟机 $VM_NAME 创建完成"
echo "  控制台 : virsh console $VM_NAME   (Ctrl+] 退出)"
[[ -n $VM_IP ]] && echo "  SSH    : ssh ${CI_USER}@${VM_IP}" \
                || echo "  IP     : 暂未获取，稍后运行 virsh domifaddr $VM_NAME"
echo "  首次启动 cloud-init 需要 1~2 分钟，完成后可卸载 ISO:"
echo "           virsh change-media $VM_NAME $CI_ISO --eject --config"
