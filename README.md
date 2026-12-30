# Proxmox 上の Kubernetes

Atlantis の `proxmox-k8s` プロジェクトで、Ubuntu 26.04 の特権 LXC 6台に Kubernetes を構築します。control plane は kubeadm の stacked etcd 構成です。

| Proxmox | Control plane | Worker |
| --- | --- | --- |
| `proxmox01` | `k8s-controll00` · `10.2.1.201` | `k8s-worker00` · CT 204 · `10.2.1.204` |
| `proxmox02` | `k8s-controll01` · `10.2.1.202` | `k8s-worker01` · CT 205 · `10.2.1.205` |
| `proxmox03` | `k8s-controll02` · `10.2.1.203` | `k8s-worker02` · CT 206 · `10.2.1.206` |

- Kubernetes API は `https://10.2.1.207:8443`。3台の control plane 上で Keepalived と HAProxy が VIP と API の転送を担当します。
- 全ノードは Proxmox EVPN の `mainvm` に接続します。ゲートウェイは `10.2.0.1`、MTU は 1370、Pod CIDR は `10.244.0.0/16` です。`10.2.1.209` は Argo CD の LoadBalancer 用に予約しています。
- LXC のルートディスクは 3 台すべてで利用可能な `Ceph_RBD` に置きます。Proxmox でコンテンツタイプ `rootdir` を有効にしてください。
- Terraform state は Atlantis の永続ボリューム内の `/home/atlantis/.atlantis/infra-proxmox-k8s.tfstate` に保存します。このファイルも Atlantis のバックアップに含めてください。

## 初回適用の準備

1. `10.2.1.201–207` と CT ID `201–206` を確保します。VNet 上のゲストから Ubuntu と Kubernetes のパッケージ配布元、GitHub、`registry.k8s.io`、`ghcr.io` に接続できることを確認してください。EVPN の制御プレーンでは、ユニキャスト VRRP と VIP 移動時の Gratuitous ARP が通る必要があります。
2. 対象の3台で `local` に LXC テンプレートを用意します。必要なホストで `pveam download local ubuntu-26.04-standard_26.04-1_amd64.tar.zst` を実行します。
3. 3台の Proxmox に最新の [pve-bootstrap.sh](kubernetes/scripts/pve-bootstrap.sh) を root 所有の `/usr/local/sbin/atlantis-k8s-bootstrap` として配置します。ホスト側で `overlay`、`br_netfilter`、`vxlan`、`nf_conntrack`、`nfs` を `/etc/modules-load.d/` に登録します。
4. Atlantis の実行ユーザーが読める `$HOME/.atlantis/proxmox-k8s/` に専用 SSH 鍵 `id_ed25519` と検証済みの `known_hosts` を配置します。各 Proxmox の root の authorized keys に、Atlantis からの実際の送信元 IP を指定して公開鍵を登録します。

   ```text
   from="192.168.0.101",restrict,command="/usr/local/sbin/atlantis-k8s-bootstrap" ssh-ed25519 <Atlantis専用公開鍵>
   ```

   特権 LXC と Kubernetes の設定を実行するため、Atlantis で plan・apply を実行できるリポジトリの書き込み権限は、Proxmox を管理できる利用者に限定してください。

5. PR で `atlantis plan -p proxmox-k8s` を実行し、初回なら LXC 6台と kubeadm の初期化処理が追加されることを確認します。`atlantis apply -p proxmox-k8s` は全ノードの Ready と各 control plane の API・etcd を確認します。

確認は `proxmox01` 上の `pct exec 201 -- kubectl --kubeconfig /etc/kubernetes/admin.conf get nodes -o wide` で行えます。VIP の切り替えは、API を継続監視しながら現在の VIP 所有ノードの Keepalived を停止し、別ホストへの移動を確認します。

## 初期化が途中で止まった場合

- CT 201 に `/etc/kubernetes/.atlantis-init-pending` が残っている場合は、`kubeadm init` の出力と `journalctl -u kubelet` を確認します。初回構築で参加済みのノードや保持すべきデータがないと確認できた場合は、原因を解消してから CT 201 で `kubeadm reset` を行い、残った初期化状態を確認したうえで `.atlantis-init-pending` を削除して apply を再実行します。運用中クラスタの場合は、既存の CA と etcd を維持する復旧手順を使ってください。
- CT 201 は Terraform の削除・置換から保護しています。旧リソースアドレスで管理済みの場合、plan では CT 201 のアドレス移動が表示されます。CT 201 を失った場合は、既存クラスタの control plane として復元してから apply を再開します。
- CT 202 または 203 に `/etc/kubernetes/.atlantis-join-pending` が残った場合は、kubelet のログと既存 etcd のメンバーを調べます。既存クラスタの control plane として復旧済みなら、API・etcd・Node の control plane ラベルを確認してからマーカーを削除します。再参加させる場合は、既存 etcd のクォーラムを保ったまま失敗したメンバーとゲストの状態を整理してからマーカーを削除します。

## Pod の永続ボリューム

既存の CephFS を NFS-Ganesha で公開し、Kubernetes NFS CSI が専用エクスポート内に PVC ごとのディレクトリを作ります。worker は NFSv4.1 で接続し、CephX キーはゲートウェイ側で管理します。PVC は `storageClassName: ceph-nfs` と `ReadWriteMany` を指定できます。このクラスはファイル共有用で、PVC の要求サイズはディレクトリのクォータとして強制されません。単一の信頼境界に属するワークロードで使ってください。[CephFS の NFS エクスポート](https://docs.ceph.com/en/squid/cephfs/nfs/) · [NFS CSI のパラメーター](https://github.com/kubernetes-csi/csi-driver-nfs/blob/v4.13.6/docs/driver-parameters.md)

1. CephFS 上に Kubernetes 専用ディレクトリを用意し、プライベートネットワーク上の NFS-Ganesha で `/kubernetes-pvc` として公開します。エクスポートと TCP 2049 の接続元を worker の IP `10.2.1.204–206` に限定し、ゲートウェイで root squash を有効にします。CSI によるディレクトリ作成とスモークテストが通るよう、エクスポートのルートは squash 先の UID/GID（テストの既定は `65534`）が書き込める所有権・権限にします。別 UID のアプリには専用の権限設定を用意します。
2. Atlantis で Kubernetes の構築が完了したら、クラスタ管理者の kubeconfig と Kubernetes v1.35 に対応する `kubectl`、Helm を使って導入します。第2引数は実際の NFS ゲートウェイの DNS 名または IPv4 アドレスです。

   ```bash
   bash kubernetes/storage/install-ceph-nfs.sh kubernetes-admin@kubernetes nfs.example.internal
   ```

3. テスト用 PVC に worker 00 から書き込み、worker 01 で同じデータを読めることを確認します。

   ```bash
   ctx=kubernetes-admin@kubernetes
   kubectl --context "$ctx" apply -f kubernetes/storage/nfs-smoke-test.yaml
   k=(kubectl --context "$ctx" -n ceph-nfs-smoke)
   "${k[@]}" rollout status deployment/nfs-smoke --timeout=5m
   "${k[@]}" exec deployment/nfs-smoke -- sh -c 'echo ceph-nfs-ok > /data/probe'
   "${k[@]}" patch deployment nfs-smoke --type=merge \
     -p '{"spec":{"template":{"spec":{"nodeSelector":{"kubernetes.io/hostname":"k8s-worker01"}}}}}'
   "${k[@]}" rollout status deployment/nfs-smoke --timeout=5m
   "${k[@]}" get pod -l app=nfs-smoke -o wide
   "${k[@]}" exec deployment/nfs-smoke -- grep -Fx ceph-nfs-ok /data/probe
   ```

   `FailedMount` が出た場合は、worker LXC からの TCP 2049 の疎通、エクスポートの接続元制限、NFS CSI のノードプラグインのログを確認します。テスト用 namespace を削除しても `Retain` ポリシーで PV と NFS ディレクトリが残るため、不要と確認してから管理者が回収します。

## Argo CD

クラスタ外の Atlantis が `argocd` プロジェクトで Argo CD と MetalLB の Helm リリースを管理します。チャートのバージョンは [main.tf](argocd/main.tf)、IP プール・L2 広告・Service の設定は [values.yaml](argocd/values.yaml) にあります。Terraform state の `/home/atlantis/.atlantis/infra-argocd.tfstate` は Atlantis のバックアップに含めてください。

GitHub の Webhook は Cloudflare Tunnel 経由で Atlantis に届きます。Docker00 上の Atlantis Compose では `BIND_ADDRESS=192.168.0.101` を使い、Tunnel のオリジン `http://192.168.0.101:4141` に合わせます。Webhook が届かない場合は、公開 Atlantis URL の `/healthz` が HTTP 200 を返すことを確認してください。

1. Kubernetes の構築完了後、Atlantis コンテナから API VIP `https://10.2.1.207:8443` と Helm リポジトリに到達できることを確認します。Docker00（CT 101）は `mainvm` の `eth1`（`10.2.1.208/27`）経由で API に接続し、デフォルトゲートウェイには管理 LAN の `192.168.0.1` を使います。
2. クラスタ CA と API VIP を含む `atlantis-argocd` 専用の kubeconfig を、コンテナ内の `/home/atlantis/.atlantis/argocd/kubeconfig` に配置します。ファイルは Atlantis の実行ユーザーが所有し、モードは `0600` です。現在の構成ではチャートの CRD とクラスタ RBAC を導入・更新するため、このユーザーを `atlantis-argocd` ClusterRoleBinding で `cluster-admin` に紐付けます。`kubeadm kubeconfig user` で発行するクライアント証明書は、有効期限前に更新してください。
3. PR で `atlantis plan -p argocd` を実行します。初回は `helm_release.metallb` と `helm_release.argocd` の追加を確認し、`atlantis apply -p argocd` を実行します。以降の更新もこのプロジェクトで適用します。
4. Pod と `argocd-server` の `EXTERNAL-IP` を確認します。

   ```bash
   kubectl -n argocd get pods
   kubectl -n argocd get svc argocd-server
   ```

   `mainvm` に到達できる端末では `https://10.2.1.209` から UI を開けます。初期ログインのユーザー名は `admin` で、パスワードは `argocd` namespace の `argocd-initial-admin-secret` にあります。
