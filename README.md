# 微软云专用（一键安装）

私有仓库，不要公开。Debian 12/13 新机器，root 运行。

## 一键安装

把 `install-weiruan.sh` 传到服务器后执行（代码框右上角有复制按钮）：

```bash
bash install-weiruan.sh
```

自动装好：基础组件 → BBR + TCP 调优 → VLESS 节点（10010）→ socat 保活 → S5 代理（随机端口/账号密码）→ `weiruan` 管理命令，最后打印节点链接和 S5 信息。

> 云厂商安全组记得放行 TCP 10010 和 S5 的端口。

## 日常管理命令

查看节点链接 + S5 信息：

```bash
weiruan link
```

只看 S5 信息：

```bash
weiruan s5
```

查看服务状态：

```bash
weiruan status
```

重启节点和保活：

```bash
weiruan restart
```

换 UUID 并生成新链接（旧链接立即作废）：

```bash
weiruan passwd
```

查看节点日志：

```bash
weiruan log
```

检查配置：

```bash
weiruan check
```

## 只装 S5（不装节点）

```bash
bash install-s5.sh
```
