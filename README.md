<div align="center">

# sing-box多协议代理工具

![Debian](https://img.shields.io/badge/Debian-A81D33?logo=debian&logoColor=white)
![Ubuntu](https://img.shields.io/badge/Ubuntu-E95420?logo=ubuntu&logoColor=white)
![Fedora](https://img.shields.io/badge/Fedora-294172?logo=fedora&logoColor=white)
![Alpine](https://img.shields.io/badge/Alpine-0D597F?logo=alpinelinux&logoColor=white)
![Red Hat](https://img.shields.io/badge/Red%20Hat-EE0000?logo=redhat&logoColor=white)
[![npm](https://img.shields.io/badge/npm-CB3837?logo=npm&logoColor=white)](https://www.npmjs.com/package/node-sbx)
[![PyPI](https://img.shields.io/badge/PyPI-3775A9?logo=pypi&logoColor=white)](https://pypi.org/project/singbox)
[![Docker](https://img.shields.io/badge/Docker-2496ED?&logo=docker&logoColor=white)](https://hub.docker.com/r/eooce/sbx)

sing-box是一个强大的代理脚本，多种环境下使用。它支持多种代理协议（VLESS-reality-verison、VMess-ws-tls(tunnel)、Hysteria2、Tuic），并集成了哪吒(v0/v1)探针功能。

---

Telegram交流反馈群组：https://t.me/eooceu

</div>


# 1：vps一键命令，已集成到ssh工具箱中
* 注意nat小鸡安装完一键脚本之后需手动更改订阅端口和节点端口在允许范围内的端口，否则节点不通
* 可在脚本前添加PORT变量，随脚本一起运行，即可定义端口，需确保PORT端口后面的3个端口可用，否则节点不通
* 可选环境变量PORT CFIP CFPORT

## VPS一键四协议安装脚本
```
bash <(curl -Ls https://raw.githubusercontent.com/sixiangye/sing-box/main/sing-box.sh)
```
## vps带端口变量运行示列(NAT机)
PORT=开放的端口 确保后面有3个端口可用
```
PORT=你的端口 bash <(curl -Ls https://raw.githubusercontent.com/sixiangye/sing-box/main/sing-box.sh)
```
### 快捷指令和命令行参数
快捷指令：sb
```
用法: [sb] [参数], 示例: sb -c(查看节点信息)

  sb -c    查看节点信息和订阅链接
  sb -r    重新获取argo临时隧道并更新到订阅
  sb -u    无交互卸载sing-box（保留 nginx 与网站配置）
  sb -s    只读自检（nginx 归属 / 片段目录 / 互斥方式 / 订阅端口）
  sb -n    重新应用 nginx 订阅配置（升级/修复脚本后幂等执行）
  sb -h    显示此帮助信息
```

> **升级/修复后必须重新应用**：`sb -i` 在已安装机器上只会提示并退出，不会重建订阅片段；
> 换用新脚本后请执行 `sb -n`（或菜单 `7 → 2`），再用 `sb -s` 确认自检全绿。

### 与 Nginx-X 等 Nginx 管理工具共存

本脚本只拥有自己的订阅片段（`# managed_by=sing-box`），不改写 `/etc/nginx/nginx.conf`、不重启/停止 nginx 服务：

* 订阅片段目录从 `nginx.conf` 的 include 图推导（Alpine 优先 `http.d`，其余 `conf.d`）。
* 订阅端口必须独占，默认拒绝 `80/443` 以及已被其他 server 占用的端口；确需共享时用 `SB_ALLOW_SHARED_PORT=1`（共享端口的"仅域名访问"由 Nginx-X 侧自动避让）。
* 配置写入与 `nginx -t` 在同一把目录锁内完成（优先 `flock --close`），重载后复核端口监听与 `error.log` 中的 `bind() failed`，失败只回滚本片段。
* "关闭节点订阅"只停用片段并重载，**不再停止整个 nginx 服务**。
* 卸载默认**不卸载 nginx、不回滚 nginx.conf**；只有 nginx 由本脚本安装（`/etc/sing-box/.installed-by-sb`）且无 Nginx-X 时，才允许在确认后卸载。
* 首装只刷新软件源索引，不执行全系统升级，避免改掉 Nginx-X 用 nginx.org 源安装的 nginx 版本。

### 节点 IP 家族（IPv4 / IPv6）
节点地址与订阅链接默认使用 **IPv4**（多数客户端与订阅转换器只有 IPv4）。策略按以下优先级决定：
1. `/etc/sing-box/ip-family`（`ipv4`/`ipv6`，持久化，由切换功能写入）；
2. 环境变量 `SB_IP_FAMILY=ipv4|ipv6`；
3. 默认 `ipv4`。
取地址规则（`get_realip`）：先按偏好家族取公网 IP；若该家族不可用**或出口是 WARP/代理**（`ipinfo.io/org` 命中 Cloudflare/UnReal/AEZA/Andrei），自动回退另一家族；仅当两族都取不到时才返回空并告警。IPv6 地址一律以 `[addr]` 方括号写入节点链接与订阅 URL。
切换方式：
```bash
sb --node-ip ipv4     # 节点与订阅切到 IPv4（同时记录偏好，后续改端口/端口跳跃沿用）
sb --node-ip ipv6     # 切到 IPv6（地址带方括号）
```
也可以在菜单 **6. 修改节点配置 → 7/8** 操作。切换会同时重建 `url.txt` 与 `sub.txt`，并把偏好写入 `/etc/sing-box/ip-family`，因此**不会出现“节点改了但订阅还是旧的/还是 IPv6”**。
> 注意：`vmess://` 节点的地址取自 **CFIP 优选域名/IP**（菜单 6 修改），不随该开关变化；`vless/hysteria2/tuic/anytls/socks/ss` 会一起切换。

### 本地回归（无需真实 nginx）

仓内自带端到端用例，用仿真 `nginx`/`ss`/`flock`/`systemctl` 执行**真实的共存层代码路径**（`test/fakebin` 只在测试时覆盖 PATH，不会改动系统）：

```bash
bash tests/nginx_coexist_e2e.sh     # 期望输出：RESULT: ALL CASES PASSED
```

覆盖：`nginx -T` 指令解析（pid/error_log 的**行尾分号**与缩进行）、`flock --close` 子进程的函数导出、`nginx -t` 失败与 bind 失败**只回滚自身**、历史日志不误伤、单行 `server { listen ...; }` 的端口冲突自动换端口、`-i` 已安装提示 `sb -n`、`-u` 保留 nginx 与主配置。用例只依赖 bash + 常用 coreutils，Linux/macOS 同样可跑。

## ssh综合工具箱一键脚本
```
bash <(curl -Ls ssh_tool.eooce.com)
```

# 2：Serv00|CT8一键安装脚本,集成哪吒探针,全自动安装
* 官方更新的[ToS](https://forum.serv00.com/d/2787-april-cleaning-and-new-tos),自行斟酌是否安装
* 一键四协议安装脚本，vmess-ws|vmess-ws-tls(argo)|hy2|tuic5默认解锁GPT和奈飞
* 支持自定义哪吒参数、Argo等参数随脚本一起运行
* 列如：UUID=123456 ARGO_DOMAIN=2go.admin.com ARGO_AUTH=abc123 UPLOAD_URL=https://merge.serv00.net
* v0哪吒变量形式:NEZHA_SERVER=nezha.abc.com  v1哪吒变量形式:NEZHA_SERVER=nezha.abc.com:8008,v1不需要NEZHA_PORT变量
* 需要订阅自动上传到汇聚订阅器，需先部署Merge-sub项目，部署时填写UPLOAD_URL环境变量为部署的首页地址,例如：UPLOAD_URL=https://merge.serv00.net
* 客户端跳过证书验证需设置为true，否则hy2和tuic不通

## Serv00|CT8一键四协议安装脚本vmess-ws|vmess-ws-tls(argo)|hy2|tuic5
* 交互式4合1中加入全自动保活服务,只安装1没有保活，安装1和2或者直接安装2
```
bash <(curl -Ls https://raw.githubusercontent.com/eooce/sing-box/main/sb_serv00.sh)
```

## Serv00|CT8一键四协议无交互安装脚本vmess-ws|vmess-ws-tls(argo)|hy2|tuic5，全自动安装节点+全自动保活
* 默认不安装哪吒和TG提醒，如需要，在脚本前添加环境变量随脚本一起运行即可
* 可选环境变量：CHAT_ID BOT_TOKEN UUID NEZHA_SERVER NEZHA_PORT NEZHA_KEY ARGO_DOMAIN ARGO_AUTH CFIP CFPORT SUB_TOKEN
* v0哪吒变量形式:NEZHA_SERVER=nezha.abc.com  v1哪吒变量形式:NEZHA_SERVER=nezha.abc.com:8008,v1不需要NEZHA_PORT变量
* 需要订阅自动上传到汇聚订阅器，需先部署Merge-sub项目，部署时填写UPLOAD_URL环境变量为部署的首页地址,例如：UPLOAD_URL=https://merge.serv00.net
* ARGO_AUTH变量使用json时，ARGO_AUTH=‘json’  需用英文输入状态下的单引号包裹，例如：ARGO_AUTH='{"AccountTag":"123","TunnelSecret":"123","TunnelID":"123"}' 
```
bash <(curl -Ls https://raw.githubusercontent.com/eooce/sing-box/main/sb4.sh)
```

* 带TG提醒、哪吒v1、argo固定隧道运行示列,里面的参数替换为自己的，不需要的变量直接删除,固定隧道密钥可以为token或json
```
CHAT_ID=12345 BOT_TOKEN=5678:AA812jqIA NEZHA_SERVER=nezha.abc.com:8008 NEZHA_KEY=abc123 ARGO_DOMAIN=abc.2go.com ARGO_AUTH='{"AccountTag":"123","TunnelSecret":"123","TunnelID":"123"}' bash <(curl -Ls https://github.com/eooce/Sing-box/releases/download/00/sb4.sh)
```


## Serv00|CT8一键三协议安装脚本vless-reality|hy2|tuic5
```
bash <(curl -Ls https://raw.githubusercontent.com/eooce/sing-box/test/sb_00.sh)
```

## Serv00|CT8 hysteria2无交互一键安装脚本
* 复制脚本回车全自动安装节点+全自动保活
* 默认不安装哪吒和TG提醒，如需要，在脚本前添加环境变量随脚本一起运行即可,v1不需要NEZHA_PORT变量
* v0哪吒变量形式:NEZHA_SERVER=nezha.abc.com  v1哪吒变量形式:NEZHA_SERVER=nezha.abc.com:8008
* 可选变量：CHAT_ID BOT_TOKEN UUID NEZHA_SERVER NEZHA_PORT NEZHA_KEY SUB_TOKEN
```
bash <(curl -Ls https://github.com/eooce/Sing-box/releases/download/00/2.sh)
```

## Serv00|CT8 tuic无交互一键安装脚本
* 复制脚本回车全自动安装节点+全自动保活
* 默认不安装哪吒和TG提醒，如需要，在脚本前添加环境变量随脚本一起运行即可,v1不需要NEZHA_PORT变量
* v0哪吒变量形式:NEZHA_SERVER=nezha.abc.com  v1哪吒变量形式:NEZHA_SERVER=nezha.abc.com:8008
* 可选变量：CHAT_ID BOT_TOKEN UUID NEZHA_SERVER NEZHA_PORT NEZHA_KEY SUB_TOKEN

```
bash <(curl -Ls https://github.com/eooce/Sing-box/releases/download/00/tu.sh)
```

## Serv00|CT8 vmess-ws-tls(argo)一键脚本
* 复制脚本回车全自动安装节点+全自动保活
* 默认不安装哪吒和TG提醒，如需要，在脚本前添加环境变量随脚本一起运行即可,v1不需要NEZHA_PORT变量
* v0哪吒变量形式:NEZHA_SERVER=nezha.abc.com  v1哪吒变量形式:NEZHA_SERVER=nezha.abc.com:8008
* 可选变量：CHAT_ID BOT_TOKEN UUID ARGO_DOMAIN ARGO_AUTH NEZHA_SERVER NEZHA_PORT NEZHA_KEY CFIP CFPORT SUB_TOKEN 

```
bash <(curl -Ls https://github.com/eooce/Sing-box/releases/download/00/00_vm.sh)
```




# 3：游戏机hosting
## sing-box玩具四合一，默认解锁GPT和奈飞
* node,python,java,go环境的游戏玩具搭建singbox节点，集成哪吒探针服务
* 玩具默认vmess-argo ，支持多端口的玩具可自行添加端口变量同时开启4协议节点
* 对应文件夹即对应环境请下载对应文件夹里的文件上传并赋予权限，修改变量后运行
* ARGO_DOMAIN和ARGO_AUTH两个变量其中之一为空即启用临时隧道，反之则使用固定隧道
* 无需设置NEZHA_TLS,当哪吒端口为{443,8443,2096,2087,2083,2053}其中之一时，自动开启tls

## 游戏机hosting可选变量
  | 变量名        | 是否必须 | 默认值 | 备注 |
  | ------------ | ------ | ------ | ------ |
  | PORT         | 否 |  3000  |http订阅端口，对应的主运行文件中修改，列如：index.js,app.py中 |
  | ARGO_PORT    | 否 |  8001  |argo隧道端口，固定隧道token需和cloudflare后台设置的一致      |
  | UUID         | 否 | bc97f674-c578-4940-9234-0a1da46041b9|节点UUID和哪吒v1的UUID      |
  | NEZHA_SERVER | 否 |        | 哪吒服务端域名，v0:nz.aaa.com  v1: nz.aaa.com:8008       |
  | NEZHA_PORT   | 否 |  5555  | 哪吒端口为{443,8443,2096,2087,2083,2053}其中之一时，开启tls|
  | NEZHA_KEY    | 否 |        | 哪吒客户端KEY 或v1的NZ_CLIENT_SECRET                     |
  | ARGO_DOMAIN  | 否 |        | argo固定隧道域名，留空即启用临时隧道                        |
  | ARGO_AUTH    | 否 |        | argo固定隧道json或token，留空即启用临时隧道                 |
  | CFIP         | 否 |skk.moe | 节点优选域名或ip                                         |
  | CFPORT       | 否 |  8443  |节点端口                                                 |
  | HY2_PORT     | 否 |        | hy2端口,支持多端口的玩具可以填写，不填写该节点不通             |
  | REALITY_PORT | 否 |        | vless-reality端口，支持多端口的玩具可以填写，不填写该节点不通   |
  | TUIC_PORT    | 否 |        | tuic-v5端口，支持多端口的玩具可以填写，不填写该节点不通         |

## 游戏机hostong节点输出
* 输出sub.txt节点文件，可直接导入V2ray，nekbox，小火箭等代理软中
* 订阅：默认不开启，多端口玩具可开启：分配的域名:http端口/sub,前缀不是https，而是http，例如http://www.google.com:1234/sub

## ⚠️ 免责声明
* 本程序仅供学习了解, 非盈利目的，请于下载后 24 小时内删除, 不得用作任何商业用途, 文字、数据及图片均有所属版权, 如转载须注明来源。
* 使用本程序必循遵守部署免责声明，使用本程序必循遵守部署服务器所在地、所在国家和用户所在国家的法律法规, 程序作者不对使用者任何不当行为负责。

## 赞助
* 感谢[YXVM](https://yxvm.com/aff.php?aff=764)提供赞助 [NodeSupport](https://github.com/NodeSeekDev/NodeSupport)
---

## ⭐ Star History

感谢所有为本项目点亮 Star 的朋友们！🌟

[![Star History Chart](https://api.star-history.com/svg?repos=eooce/Sing-box&type=Date)](https://star-history.com/#eooce/Sing-box&Date)
