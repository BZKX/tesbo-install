# Tesbo 自托管安装脚本

> 还没有正式发布，镜像尚未公开，现在执行会在拉取镜像时失败。

在自己的 Linux 服务器上执行：

```bash
curl -fsSL https://raw.githubusercontent.com/BZKX/tesbo-install/main/install.sh | sudo bash
```

重复执行即升级，已有配置和数据会保留。

## 准备

- 一台有公网 IP 的服务器：x86_64 或 ARM64，2G 内存以上，剩余磁盘 10G 以上，推荐 Ubuntu 24.04
- 一个已解析到这台服务器的域名
- 防火墙和云服务器安全组放行 80、443、4443
- 特斯拉开发者应用的 Client ID 和 Client Secret
