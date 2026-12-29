# KVM iSCSI 共享存储自动搭建脚本

在 KVM 宿主机上运行，通过 libvirt + SSH 自动把虚拟机配置成 iSCSI 共享存储服务器（targetcli/LIO）和客户端（iscsi-initiator-utils）。适用于 RAC 等需要共享盘的实验环境。

已在 RHEL 10.2 上测试；也支持 Oracle Linux（按版本自动匹配安装 DVD）。

## 前提

- 在 KVM 宿主机上运行，当前用户能执行 `virsh -c qemu:///system`
- 能免密 SSH 到服务器和客户端的 root：`ssh-copy-id root@<IP>`
- 虚拟机没有软件源时，需要宿主机上有对应版本的安装 DVD（默认在 `/work/software/linuxiso`），脚本会把它换进虚拟机光驱作为本地源

## 0. 创建虚拟机（可选）

`create-vm.sh` 基于 qcow2 KVM 模板（RHEL / Oracle Linux）+ cloud-init 快速创建虚拟机，可用来准备存储服务器和客户端节点。

```bash
vi vm.conf                                      # 模板路径、规格、账号、网络
sudo ./create-vm.sh -c vm.conf                  # 按配置创建
sudo ./create-vm.sh -c vm.conf -n node2         # 同一配置再建一台，只换名字
sudo ./create-vm.sh -c vm.conf -n node2 -i 192.168.122.52/24
sudo ./create-vm.sh -c vm.conf -n node2 -d      # 删除虚拟机及其磁盘
```

创建后 `ssh-copy-id root@<IP>`，即可运行下面的脚本。

## 服务器端

```bash
vi iscsi.conf                          # 设置 SERVER_IP、SHARE_SIZE 等
./setup-iscsi-server.sh -c iscsi.conf
./setup-iscsi-server.sh -c iscsi.conf -i 192.168.122.111 -s 200G   # 命令行覆盖
```

做的事情：

1. 按 IP 找到虚拟机；先检查是否已搭建过（存在 `vg_storage` 或 iSCSI target 则退出，不做任何改动）
2. 无软件源时挂载安装 DVD 作为本地源
3. 新建 `SHARE_SIZE` 大小的 qcow2 盘并热插到虚拟机
4. 建 LVM：`SMALL_LUNS` 指定的小 LUN（默认 3×1G，供 OCR/投票盘），剩余空间平均分成 `DATA_LUN_COUNT` 个数据 LUN
5. targetcli：创建 target、LUN（以及 `CLIENT_IQNS` 指定的 ACL，默认不建），portal 绑定 `SERVER_IP:3260`，`saveconfig`，开机自启；firewalld 运行时放行 3260
6. 在服务器本机做一次环回登录测试（`LOOPBACK_TEST`），测完清理

## 客户端

```bash
vi iscsi-client.conf                   # 设置 SERVER_IP、CLIENT_IPS
./setup-iscsi-client.sh -c iscsi-client.conf
./setup-iscsi-client.sh -c iscsi-client.conf -i "192.168.122.126 192.168.122.127"
```

做的事情（对 `CLIENT_IPS` 中的每台机器）：

1. 从服务器读取 target IQN、ACL、LUN 数量（`TARGET_IQN` 留空时自动使用唯一的那个）
2. 按主机名为每台客户端生成独立的 IQN（`<target 前缀>:<主机名>`），不在服务器 ACL 中时自动添加（`ADD_ACL`）；主机名重复或 IQN 正被别的客户端使用时退出
3. 无软件源时挂载安装 DVD 作为本地源
4. 安装 `iscsi-initiator-utils`，设置 InitiatorName，发现并登录，设置开机自动登录
5. 校验 LUN 数量与服务器一致，并对每个 LUN 做只读测试（不写数据）

脚本可重复执行，已登录的客户端只做检查。

## 多路径（multipath）

在客户端配置完成后，为服务器和客户端加第二条存储网络，配置 device-mapper-multipath：

```bash
vi iscsi-multipath.conf                # 设置 SERVER_IP、CLIENT_IPS、MPATH_ALIASES 等
./setup-iscsi-multipath.sh -c iscsi-multipath.conf
./setup-iscsi-multipath.sh -c iscsi-multipath.conf -i 192.168.122.127   # 只处理指定客户端
```

做的事情：

1. 创建隔离的 libvirt 网络 `STORAGE_NET`（默认 `iscsi-net`，192.168.100.0/24），已存在则跳过
2. 给服务器和每台客户端热插一块该网络的网卡，用 nmcli 配置：服务器为固定 IP `SERVER_IP2`，客户端为 DHCP
3. 服务器添加第二个 portal `SERVER_IP2:3260`，并让 `target.service` 在 `network-online.target` 之后启动，确保开机时能绑定该 IP
4. 客户端：
   - 通过第二个 portal 登录，两条路径都设为开机自动登录
   - 把路径故障超时 `replacement_timeout` 从 120 秒缩短为 15 秒
   - 安装并启用 `device-mapper-multipath`
   - 按 LUN 顺序用 WWID 起别名（`MPATH_ALIASES`，默认 `ocr1 ocr2 ocr3 data1`）。WWID 来自服务器，所以所有节点上的别名一致
5. 校验每个 LUN 都有 2 条 active 路径
6. 故障切换测试（`FAILOVER_TEST`）：断开服务器的存储网卡，确认客户端仍可读，恢复后确认路径回到 2 条

配置多路径后，客户端请使用 `/dev/mapper/<别名>` 访问共享盘，不要再直接用 `/dev/sdX` 或 by-path 路径。查看状态：`multipath -ll`。

## 注意

- **每台客户端的 IQN 必须不同**。同名客户端会被服务器当成同一台，互相踢下线，日志里反复出现 `detected conn error (1020)`。旧版脚本默认共用 `...:client`，重新运行 `setup-iscsi-client.sh` 即可改为独立名称（共享盘需未在使用），之后在服务器上删除旧 ACL
- 未启用 CHAP，仅适合实验环境
- 客户端请使用 `/dev/disk/by-path/ip-<IP>:3260-iscsi-<IQN>-lun-N` 访问共享盘，`sdX` 盘符重启后可能变化
- 多节点同时访问同一块盘需要集群感知的软件（ASM、GFS2、OCFS2 等），不要直接在上面建普通文件系统共用
