# Route Switch (M2)

macOS 专属菜单栏（status bar）小工具，无 GUI 窗口、无 Dock 图标，常驻顶部状态栏。

## 功能

状态栏图标（`network` 图标）点击后弹出的**路由组菜单项由配置文件驱动**（见下文），
每个组一个菜单项，另有两项固定：

| 菜单项 | 行为 |
| --- | --- |
| *（每组一项）* | 一键 add / delete 组内全部路由；弹出前检查，全部存在时显示 ✓ |
| **Auto start** | 切换开机自启（LaunchAgent）；菜单弹出前检查配置是否存在并显示 ✓ |
| **Quit** | 退出应用（⌘Q） |

## 配置文件（M2）

路径：`~/.config/route-switch/routes.yaml`（首次启动自动生成模板；
可用环境变量 `ROUTE_SWITCH_CONFIG` 覆盖，便于多套配置/测试）。

第一层 = **组**（= 一个菜单项），第二层 = 组内 route 列表，**以组为单位 add / delete**：

```yaml
# 注释用 #；via 与 gateway 互为别名；值可加引号
ric-lan:
  - dest: 192.168.2.0/24
    via: 192.168.4.180
  - dest: 192.168.100.0/24
    gateway: 192.168.4.180

lab:
  - dest: 10.0.0.0/8
    via: 10.1.1.1
```

- 菜单每次弹出时重新读取解析（保存即生效，无需重启）。
- 解析失败不影响使用：菜单保留**上一次有效配置**，底部出现"⚠ routes.yaml 有 N 处错误"
  提示行（悬停看逐条错误，或跑 `--config-check` 看带行号详情）。
- 校验：dest 必须是合法 CIDR、via/gateway 必须是合法 IPv4；未知字段/组名重复/空组/
  Tab 缩进都会报错。

### 交互逻辑（每组，三态）

| 组状态 | 菜单显示 | 点击行为 |
| --- | --- | --- |
| 全部存在 | `✓` | 删除全部 |
| **部分存在** | `◐`（tooltip 显示 n/N） | **仅清退已存在的**（收敛回干净 off 态） |
| 一条都没有 | 无标记 | 添加全部 |

- 菜单每次弹出时 `netstat -rn -f inet` 刷新状态；tooltip 展示逐条 ✓/✗ 与点击动作提示。
- "部分存在"点击选择**清退**而非"补齐"：补齐依赖当时的网络环境（网关可达），环境变化时
  补齐必败；清退是必然可执行的收敛方向，保证任何残留路由都有退出路径（不会卡死）。
  想恢复 on 态，清退后再点一次即可（两击：◐ → off → on）。
- 执行后核验路由表，未生效/未删除干净时弹窗；授权框取消则静默返回。
- **生效（添加）为事务式**：逐条添加，任何一条真实失败即中止，并**自动撤销本次操作中已
  添加成功的路由**（整组回到干净 off 态后报错，不会留下"半生效"状态）。开始前就存在的
  路由、以及幂等命中（`File exists`）的条目不属于本次操作，一律不会被撤销。删除操作保持
  尽力而为（幂等），无需回滚。

## 权限说明

增删路由需要 root。应用**只管执行、不管理系统授权配置**，执行链固定两级：

1. 首选 `sudo -n -- /sbin/route ...`——若系统侧已配好 sudo NOPASSWD（由用户/管理员负责），
   全程无授权框；
2. `sudo -n` 被拒（需要密码）时自动回退 `osascript ... with administrator privileges`，
   弹一次系统授权框，功能不中断；该路径下添加同样以**单段事务式 shell 脚本**执行
   （脚本内置"任一条失败 → 撤销本次已加项"），一次授权即完成整个事务。

实现细节：`route add` 对已存在路由也返回退出码 0（只在 stderr 打 `File exists`，成功 banner
走 stdout），因此"本次新增 vs 已存在"以 **stderr 内容**判定而非退出码——这是回退只撤销
本次操作、不误删既有路由的关键。

检查路由表（netstat）始终为普通权限，不打扰。

### 想要免弹框？（系统/用户侧自理，非应用职责）

在 `/etc/sudoers.d/` 添加**精确命令**的 NOPASSWD 规则（`visudo -cf` 校验后落盘，0440 root）。
规则须与执行命令逐字一致，形如：

```
speed ALL=(root) NOPASSWD: /sbin/route -n add -net 192.168.2.0/24 192.168.4.180, \
                           /sbin/route -n delete -net 192.168.2.0/24 192.168.4.180
```

修改 `routes.yaml` 增删 route 后，请同步维护这些规则；缺规则不会导致应用出错，
只会回退为授权框。

## 构建与运行

```bash
./build.sh        # swift build -c release → dist/RouteSwitch.app（ad-hoc 签名）
open dist/RouteSwitch.app
```

直接跑（不打包，调试用）：

```bash
swift run -c release
```

## 目录结构

```
Package.swift                    # SPM 可执行目标（macOS 12+, Swift 5.5+）
Sources/RouteSwitch/main.swift   # 全部逻辑：YAML 配置 / netstat 解析 / 状态栏菜单 / 提权执行
Resources/Info.plist             # LSUIElement=true（Agent 应用，无 Dock）
build.sh                         # 构建 .app bundle
~/.config/route-switch/routes.yaml  # 用户配置（运行时生成，见上）
```

## Auto start（M1）

开机自启基于 **LaunchAgent** 实现（macOS 12 无 SMAppService，用经典方案）：

- 实现：`~/Library/LaunchAgents/local.dev.route-switch.plist`（`RunAtLoad=true`，
  `ProgramArguments` 指向当前运行实例的可执行文件路径），开启 = 写 plist + `launchctl load`，
  关闭 = `launchctl unload` + 删 plist。
- check 状态 = plist 是否存在；悬停 tooltip 显示 plist 路径。
- 与 ric-lan 相同的交互回路：点击时后台执行 → 事后核验 → 失败弹窗。
- 单实例护栏：同 bundle id 已有实例在跑时，后启动的实例自动退出（防止登录自启 + 手动 open 双图标）。
- 注意：通过菜单切换时 plist 记录的是**当前 .app 的路径**；如果之后移动了 `RouteSwitch.app`，
  关闭再重新开启一次 Auto start 即可刷新路径。

## 调试 CLI

不启动菜单栏即可验证状态（菜单 check 与 CLI 读同一数据源）：

```bash
.build/release/RouteSwitch --print-state                  # 所有组逐条 ✓/✗
.build/release/RouteSwitch --config-check                 # 校验配置（带行号错误）
.build/release/RouteSwitch --config-path                  # 打印配置文件路径
.build/release/RouteSwitch --check 10.0.0.0/24 1.2.3.4    # 检查任意一条路由
.build/release/RouteSwitch --exec <组名> apply|remove|toggle   # 走与菜单完全相同的提权执行链
.build/release/RouteSwitch --debug-add-script <组名>        # 打印 osascript 兜底的事务式添加脚本（调试）
.build/release/RouteSwitch --autostart-status             # 自启状态 ✓/✗
.build/release/RouteSwitch --autostart on|off             # 切换自启
ROUTE_SWITCH_CONFIG=~/configs/other.yaml <上述任意命令>   # 指定其它配置文件
```

## 已知限制

- 免密（sudo NOPASSWD）由系统/用户侧配置维护，应用不代管；未配置时自动回退系统授权框。
- 路由状态只在菜单弹出时刷新，非实时推送。
- 仅 IPv4；解析已兼容 netstat 的 CIDR 与 classful 截断两种写法（如 `192.168.2` ≡ `192.168.2.0/24`）。
