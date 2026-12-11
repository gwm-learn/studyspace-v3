# Troubleshooting — WSL2 Ubuntu Docker

## 1. permission denied /var/run/docker.sock

症状：

```text
permission denied while trying to connect to the Docker API at unix:///var/run/docker.sock
```

原因：当前进程没有 `docker` 组权限。`usermod` 只影响之后新建的登录会话。

处理：

```bash
id | grep docker
getent group docker
newgrp docker            # 当前终端临时生效
# 或重新打开 WSL 终端
# 或在 PowerShell: wsl --shutdown 后重进
```

确认：

```bash
docker info >/dev/null && echo ok
```

## 2. systemd 未启用

症状：

```text
System has not been booted with systemd as init system (PID 1). Can't operate.
Failed to connect to bus: Host is down
```

处理：

```bash
sudo tee /etc/wsl.conf >/dev/null <<'EOF'
[boot]
systemd=true

[user]
default=<你的用户名>
EOF
```

然后在 PowerShell 执行：

```powershell
wsl --shutdown
```

重新进入 WSL 后确认 `ps -p 1 -o comm=` 输出 `systemd`。

## 3. Docker 服务启动失败

```bash
sudo systemctl status docker --no-pager
sudo journalctl -u docker --no-pager -n 100
```

常见原因：

- **nftables/iptables 报错**：

  ```text
  Error initializing network controller: ... iptables ...
  ```

  检查后端：

  ```bash
  update-alternatives --display iptables
  ```

  在 WSL2 上通常 `iptables-nft` 可用。若刚切换到 legacy/nft，重启 Docker：

  ```bash
  sudo systemctl restart docker
  ```

  不建议用 `"iptables": false` 绕过，除非明确不需要容器网络/NAT。

- **首次启动出现 `delete table ip docker-bridges ... No such file or directory`**：

  这是清理旧规则时的正常告警，只要 `systemctl is-active docker` 为 `active` 即可忽略。

- **磁盘满**：

  ```bash
  df -h /var/lib/docker
  docker system df
  sudo systemctl stop docker
  # 用户确认后再清理
  ```

## 4. 拉取镜像失败 / 超时

先确认 DNS 和 HTTPS：

```bash
getent hosts docker.m.daocloud.io
curl -I --max-time 15 https://docker.m.daocloud.io/v2/
```

如果 Docker Hub 直连失败，使用带镜像前缀的完整名称：

```bash
docker pull docker.m.daocloud.io/library/ubuntu:18.04
docker run --rm docker.m.daocloud.io/library/hello-world
```

检查守护进程的 mirror 配置：

```bash
docker info --format '{{json .RegistryConfig.Mirrors}}'
```

修改 `/etc/docker/daemon.json` 后必须重启：

```bash
sudo systemctl restart docker
```

如果 mirror 返回 403/404，换一个可用 mirror，不要同时堆很多不可信地址。公司网络有代理时，给 Docker 配置代理（`/etc/systemd/system/docker.service.d/http-proxy.conf`）而不是只设置 shell 的 `http_proxy`。

## 5. 拉取基础镜像时 `no such host`

WSL2 的 DNS 有时会受 VPN/Windows 网络切换影响：

```bash
cat /etc/resolv.conf
ping -c 1 223.5.5.5
getent hosts mirrors.aliyun.com
```

临时处理：

```bash
sudo sh -c 'echo "nameserver 223.5.5.5" > /etc/resolv.conf'
```

长期方案是在 Windows 侧检查 WSL 网络/VPN，或在 `/etc/wsl.conf` 配置 `generateResolvConf=false`（需自行维护 resolv.conf）。改完 PowerShell 执行 `wsl --shutdown`。

## 6. 与 Docker Desktop 共存冲突

症状：

- `docker context ls` 显示 `desktop-linux`；
- `command -v docker` 指向 `/usr/bin/docker`，但 socket 在 `/mnt/wsl/docker-desktop/...`；
- 原生 `dockerd` 启动时报端口/socket 被占用。

处理：二选一。

- 用 Docker Desktop：关闭 WSL 原生 `docker.service`：

  ```bash
  sudo systemctl disable --now docker docker.socket containerd
  ```

- 用 WSL 原生 Docker：在 Docker Desktop 设置里关闭对应发行版的 WSL integration，并确认 `/etc/docker/daemon.json` 与 `docker context` 指向本机。

不要同时运行两套 daemon。

## 7. 新 Ubuntu 版本没有 Docker CE 源

Docker 官方/阿里云源的目录按 Ubuntu codename 划分。新版本刚发布时可能还没有对应目录。

安全做法：

- 使用 Ubuntu 仓库的 `docker.io`（本技能脚本会自动回退）；
- 或等待 Docker 官方支持该 codename。

**不要**把旧 codename 的源强行改名为新 codename，也不要混用不同发行版的仓库，容易出现依赖/binary 不匹配。

## 8. GPG 校验失败

```text
NO_PUBKEY ...
The following signatures couldn't be verified
```

重新下载 key：

```bash
sudo rm -f /etc/apt/keyrings/docker.asc
# 重新运行 install-docker-wsl.sh
```

脚本会校验 Docker 官方指纹：

```text
9DC8 5822 9FC7 DD38 854A  E2D8 8D81 803C 0EBF CD88
```

指纹不一致时不要使用 `--skip-key-check`，先确认下载地址是否被劫持或 mirror 是否可信。

## 9. 用户组/权限的其它问题

- 容器内写入挂载目录出现 `Permission denied`：容器用户 UID 与宿主机文件所有者不一致。构建/运行镜像时用 `--user $(id -u):$(id -g)` 或镜像内创建同 UID 用户。
- `sudo docker` 可用、普通用户不可用：说明组未生效或未加入，按第 1 节处理。
- 不要把日常用户加入 `docker` 组后又共享给不可信用户：该组等价 root。

## 10. 磁盘与 WSL 资源

```bash
docker system df
docker builder prune
docker image prune
docker container prune
```

WSL2 的虚拟磁盘只会增大不会自动缩小；需要回收空间时，先清理 Docker 数据，再在 Windows 侧用 `diskpart`/`Optimize-VHD` 压缩 VHDX（操作前备份）。

内存/CPU 限制写在 Windows 用户目录的 `.wslconfig`：

```ini
[wsl2]
memory=8GB
processors=4
```

修改后 PowerShell 执行 `wsl --shutdown`。

## 11. 安装后自检清单

```bash
docker --version
docker compose version
systemctl is-active docker
docker info --format '{{.ServerVersion}} {{.Driver}} {{json .RegistryConfig.Mirrors}}'
id | grep docker
docker run --rm docker.m.daocloud.io/library/hello-world
```
