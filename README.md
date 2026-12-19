# bbr

在支持 BBR 的 Debian / Ubuntu 上一键开启原生 BBR，保留当前内核和队列算法。

## 一键开启

以 root 执行，下载固定版本到 /root/bbr-1.1.sh，校验通过后再运行。

```bash
curl -fsSL https://raw.githubusercontent.com/9527-mmo/bbr/25335ceb5bafc7eb7957e4667151221b9dce2720/bbr.sh -o /root/bbr-1.1.sh && echo 'dad58d9692d5def886f2a4c35cafa53ad2025a070689485a349d9ce74b80e174  /root/bbr-1.1.sh' | sha256sum -c - && bash /root/bbr-1.1.sh
```

## 管理

- `bash /root/bbr-1.1.sh status` 查看默认算法和全机 TCP 连接统计
- `bash /root/bbr-1.1.sh undo` 恢复首次操作前的算法，删除助手配置
- `bash /root/bbr-1.1.sh menu` 打开交互菜单
- 只想临时测试时，下载后首次运行请加 `try` 参数，跳过上方的默认执行步骤。

配置保存在 /etc/sysctl.d/99-zz-bbr-helper.conf。需 Bash、sysctl、flock、cmp，加载模块需 modprobe，连接统计需 ss。建立新 TCP 连接后检查，旧连接可能沿用之前的算法。重启后请再次核对，其他配置可能覆盖设置。BBR 不保证提速。
