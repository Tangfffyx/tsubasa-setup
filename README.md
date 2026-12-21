# tsubasa-setup

[tsubasa](https://github.com/AFK-in-RL/tsubasa) 隧道一键安装，配合 [che](https://github.com/Tangfffyx/che-sing-box) 的「中转管理」使用。

tsubasa 能在丢包严重的国际线路上，把丢失的数据包补回来。这个脚本在境外 VPS 装服务端、在国内中间机器装客户端，再由 che 把它接成中转，手机用 Quantumult X 等客户端连中间机器即可。

```sh
wget -qO- https://raw.githubusercontent.com/Tangfffyx/tsubasa-setup/main/tsubasa.sh | bash
```

## 流量走向

```
手机（QX，用 SS2022 / AnyTLS 等普通协议）
  → 国内中间机器（che + yamabiko）
  → tsubasa 隧道（扛丢包的国际线路）
  → 境外 VPS（tsubasa 服务端）
  → 互联网
```

## 用法

1. **境外 VPS**：运行一键命令，选「1. 服务端」。装完会显示一行接入信息（`密码@IP:端口`），并提醒你在厂商控制台放行 UDP 端口（默认 15300）。
2. **国内中间机器**：先装好 che 和一个 SS2022 或 AnyTLS 节点，再运行一键命令，选「2. 中间机器」，粘贴上一步的接入信息。装完会自动检查隧道是否打通，并显示要粘贴到 che 的对接串。
3. **在中间机器的 che 里接上隧道**：「中转管理 → 本机作为中转机」，选上面的节点，落地标识填 `tsubasa`，对接串粘贴 `socks5://127.0.0.1:10808`，再到「导出配置」把中转节点导入客户端。

## 更新

tsubasa 出新版后，两台机器都再运行一次一键命令、选原来的身份：脚本会认出已安装，显示「已安装 / 最新版本」，有新版本时输 `y` 就更新，设置不变，che 和手机里也不用改。**两台都要更新，先更新服务端，再更新中间机器**（tsubasa 还是候选版，新旧版本不一定互通）。

要换服务端或端口，先选「3. 卸载」再重新安装。

## 文件位置

| 文件 | 说明 |
|---|---|
| `/etc/tsubasa/tun.env` | 服务端配置，含密码 |
| `/etc/tsubasa/yamabiko.toml` | 中间机器配置，含密码 |

服务名：`tsubasa-tun`（服务端）、`yamabiko`（中间机器）。查看日志：`journalctl -u 服务名 -n 50`。

## 注意

- **tsubasa 仅限非商业使用**（PolyForm Noncommercial 许可证）。收费拼车可能属于商业用途，需要另找作者授权。
- tsubasa 还是候选版，作者写明它的握手加密是自己设计的，**没有经过外部审查**，建议只当私人线路使用。
- 本脚本只从 tsubasa / yamabiko 官方发布页下载并校验，不转发它们的程序。
- 只支持 Debian / Ubuntu，CPU 为 amd64 或 arm64。
- 一台服务端对接一台中间机器。
- 国内机器访问 GitHub 慢时，下载超过 30 秒会提示填写 GitHub 加速地址；本机 che 里设过加速地址的会直接沿用。安装包走加速，校验值始终直连 GitHub，拿不到就取消安装。
- 线路本身不怎么丢包时，tsubasa 基本没有提升，反而会多用一点带宽补包。
