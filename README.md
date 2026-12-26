# Proxmox 上の Kubernetes

Atlantis の `proxmox-k8s` プロジェクトで、Ubuntu 26.04 の特権 LXC に Kubernetes を構築します。control plane は kubeadm の stacked etcd 構成です。

| Proxmox | Control plane | Worker |
| --- | --- | --- |
| `proxmox01` | `k8s-controll00` · `10.2.1.201` | `k8s-worker00` · `10.2.1.204` |
| `proxmox02` | `k8s-controll01` · `10.2.1.202` | `k8s-worker01` · `10.2.1.205` |
| `proxmox03` | `k8s-controll02` · `10.2.1.203` | `k8s-worker02` · `10.2.1.206` |

- Kubernetes API は `https://10.2.1.207:8443`。3台の control plane 上で Keepalived と HAProxy が VIP と API の転送を担当します。
- LXC は Proxmox EVPN の `mainvm` に接続します。ゲートウェイは `10.2.0.1`、LXC の MTU は 1370、Pod CIDR は `10.244.0.0/16` です。
- Terraform state は Atlantis の永続ボリューム内の `/home/atlantis/.atlantis/infra-proxmox-k8s.tfstate` に保存します。このファイルも Atlantis のバックアップに含めてください。

## 初回適用の準備

1. `10.2.1.201–207` と CT ID `201–206` を確保します。VNet 上の LXC から Ubuntu と Kubernetes のパッケージ配布元、GitHub、`registry.k8s.io`、`ghcr.io` に接続できることを確認してください。EVPN の制御プレーンでは、ユニキャスト VRRP と VIP 移動時の Gratuitous ARP が通る必要があります。
2. 対象の3台で `local` に同じテンプレートを用意します。必要なホストで `pveam download local ubuntu-26.04-standard_26.04-1_amd64.tar.zst` を実行します。
3. 3台の Proxmox に [pve-bootstrap.sh](kubernetes/scripts/pve-bootstrap.sh) を root 所有の `/usr/local/sbin/atlantis-k8s-bootstrap` として配置します。再起動時にも使えるよう、`overlay`、`br_netfilter`、`vxlan`、`nf_conntrack` をホストの `/etc/modules-load.d/` で読み込みます。
4. Atlantis の実行ユーザーが読める `$HOME/.atlantis/proxmox-k8s/` に専用 SSH 鍵 `id_ed25519` と検証済みの `known_hosts` を配置します。各 Proxmox の root の authorized keys に、Atlantis からの実際の送信元 IP を指定して公開鍵を登録します。

   ```text
   from="192.168.0.101",restrict,command="/usr/local/sbin/atlantis-k8s-bootstrap" ssh-ed25519 <Atlantis専用公開鍵>
   ```

   特権 LXC と Kubernetes の設定を実行するため、Atlantis で plan・apply を実行できるリポジトリの書き込み権限は、Proxmox を管理できる利用者に限定してください。

5. PR で `atlantis plan -p proxmox-k8s` を実行し、LXC 6個と kubeadm の初期化処理が追加されることを確認します。`atlantis apply -p proxmox-k8s` は6ノードが Ready になるまで待機します。

確認は `proxmox01` 上の `pct exec 201 -- kubectl --kubeconfig /etc/kubernetes/admin.conf get nodes -o wide` で行えます。VIP の切り替えは、API を継続監視しながら現在の VIP 所有ノードの Keepalived を停止し、別ホストへの移動を確認します。
