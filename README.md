# CC Switch 用量仪表盘

一个仅供本机与可信局域网使用的 CC Switch 用量仪表盘。它直接读取
`~/.cc-switch/cc-switch.db`，按 Asia/Shanghai 日期展示 Token 用量、请求状态和
估算费用；默认 USD/CNY 汇率只读来自 `~/.cc-switch/settings.json` 的 CC Switch
`usageDisplay` 设置，不要求复制数据库，也不会运行单独的外部汇率服务。

同一工作树还提供一个独立的 Windows 桌面浮动组件。它始终读取上海时区的“今天”，
通过本机看板 API 获取已经归一化的 Token、缓存命中率和 CNY 估算费用，不会直接访问或
修改 SQLite 数据库。

前后端均为本地资源，无 CDN、无前端构建步骤。Windows 上只需要 Python 3.9 或更高版本。

## 功能

- 今天、最近 7 天、最近 30 天、本月和自定义日期范围。
- 最近 5 分钟和最近 1 小时滚动窗口，使用分钟级趋势并自动刷新。
- 突出显示估算 CNY 费用，同时保留数据库中的 USD 原始估算。
- 请求数、成功率、输入/输出/缓存读取/总 Token 指标。
- 模型明细展示缓存命中率与缓存读取量，并可在“按金额”和“按总 Token”之间排序。
- 排名、占比和进度条会随模型排序指标同步切换。
- 默认跟随 CC Switch 的自动或手动 USD/CNY 汇率，设置变化会在下一次 API 刷新时生效。
- 浏览器只保存用户明确提交的手动覆盖；恢复后重新使用 CC Switch 当前汇率。
- 移动端优先布局，无横向滚动；模型用量紧跟概览，应用分布并列，每日趋势在下方全宽展示。
- 柔系粉彩「马卡龙」界面：淡紫—天空蓝渐变底、星点纹理、毛玻璃卡片、圆角胶囊按钮和 Q 版小鲸鱼女仆吉祥物。
- SVG 图表无需悬停，并适配减少动画设置。
- 加载、空数据、参数错误和数据库连接错误状态。
- 独立的 Windows WPF 浮动组件，置顶、可拖动、四边停靠、自动隐藏、右键菜单和托盘菜单。

## 界面预览

### Windows 悬浮框

<p align="center">
  <img src="verification/widget-compact-closeup.png" alt="Windows 悬浮框" width="360">
</p>

### 手机看板

<p align="center">
  <img src="verification/mobile-viewport.png" alt="手机用量看板" width="360">
</p>

### 桌面看板

<p align="center">
  <img src="verification/desktop.png" alt="桌面用量看板" width="960">
</p>

### 悬浮框多模型筛选

<p align="center">
  <img src="verification/widget-filter-multi.png" alt="悬浮框多模型筛选" width="360">
</p>

## 持久运行（推荐）

Orca 工具的终端和子进程可能随聊天或会话清理而结束。需要跨 Orca 回合持续运行时，请使用
Windows Task Scheduler 的按需任务，而不是让前台 `python server.py` 成为 Orca 子进程。

任务使用当前登录用户、`Limited` 权限和 `Interactive` 登录类型，不创建登录触发器，不需要
管理员权限，也不会在开机或登录时自动启动。关闭任务时会停止服务；注销 Windows 会结束这个
用户级交互任务。

### 安装与启动

确认 CC Switch 已运行并已产生请求日志，然后在本目录打开 PowerShell：

```powershell
.\dashboard-task.bat install
.\dashboard-task.bat start
```

`install` 只注册或更新按需任务，不启动服务。`start` 会先检查
`http://127.0.0.1:8787/api/health`：

- 已在运行时不重复启动、不重新绑定端口。
- 端口被其他程序占用时拒绝启动并报告占用 PID。
- 未安装任务时提示先执行 `install`。

如果状态为 `running-unmanaged`，说明已有前台或旧 Orca 子进程占用 8787。先从前台窗口停止它，
再执行持久任务的 `start`；管理器不会为了抢占端口而结束一个来源不明的进程。

任务动作保存的是当前工作树的绝对路径。移动或删除该工作树后，需要在新位置重新执行 `install`。

服务默认监听 `0.0.0.0:8787`。启动后的常用地址：

- 桌面：`http://127.0.0.1:8787`
- 局域网：`http://<本机局域网 IPv4>:8787`

`dashboard-task.bat start` 会打印当前桌面和局域网 URL。

### 状态

```powershell
.\dashboard-task.bat status
```

机器可读状态：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File .\manage-dashboard.ps1 -Action status -Json
```

正常持久运行时，状态应包含：

- `status: "running-task-managed"`
- `managedByTaskScheduler: true`
- `taskSchedulerAncestor: true`
- 进程链形如 `python.exe -> powershell.exe -> svchost.exe (Task Scheduler)`
- `listener.parentProcessId` 等于运行时记录中的 `runnerPid`

这可用于确认服务不是 Orca 终端、Codex 工具 shell 或其他短生命周期父进程的子进程。也可
手动运行：

```powershell
Get-ScheduledTask -TaskName CCSwitchUsageDashboard |
  Select-Object TaskName,State,Principal,Triggers
```

`status` 仅在 `running-task-managed` 时返回退出码 `0`；其他状态返回非零，便于脚本监控。

### 停止与卸载

```powershell
.\dashboard-task.bat stop
.\dashboard-task.bat uninstall
```

`stop` 会停止任务并确认 8787 端口上的看板不再响应；若 Task Scheduler 停止包装进程后 Python
仍短暂存活，脚本只会清理与当前运行时记录匹配的监听进程。`uninstall` 会停止并删除任务、
删除 `runtime.json`，但保留日志以便排查。

### 日志与退出原因

日志目录：`%LOCALAPPDATA%\CCSwitchDashboard\logs`

- `server.out.log`: Python 启动信息和 URL。
- `server.err.log`: 请求日志、Python 错误和 traceback。
- `launcher.log`: 任务包装器的 `runner_started`、`server_process_started`、
  `server_process_exited`、`runner_failure`、`stop_requested` 等事件。
- `%LOCALAPPDATA%\CCSwitchDashboard\runtime.json`: 当前任务包装器 PID、Python PID、端口和状态。

据此区分：

- `server_process_exited ... exitCode=非零`: 应用启动失败或异常退出。
- `runner_failure`: 包装器无法找到 Python、端口冲突或启动进程失败。
- 运行时仍标记 `running`、没有退出事件、任务已停止:
  状态脚本报告 `terminated-externally-or-task-stopped`，表示进程很可能被外部结束或任务被停止。

## Windows 浮动组件

浮动组件使用 Windows 自带的 Windows PowerShell 5.1 和 WPF，无需安装 .NET SDK、
Electron 或其他第三方运行时。发布后的入口位于
`%LOCALAPPDATA%\CCSwitchUsageWidget\app`，并通过独立的按需计划任务
`CCSwitchUsageWidget` 启动。它不会修改或停止已有的 `CCSwitchUsageDashboard`
Web 服务任务。组件目标尺寸为更窄的 `168×58` 逻辑像素，采用奶白柔光玻璃（淡紫径向渐变 +
长春花蓝强调色 + 珊瑚色费用）的紧凑双行排版，四个表面圆角为 `14` 像素。窗口优先请求
Windows acrylic 桌面模糊（浅色乳白紫着色）；系统不支持时自动退回接近不透明的奶白表面。
玻璃表面直接铺满窗口，不再额外套灰色外框；文字和 1px 白色边框始终保留可读对比。

组件表面固定为两行：

- 第一行：总 Token 数值（不再显示 “Token” 字样，例如 `2.43 亿`），右侧并排五个小圆头像
  表示模型家族——蓝色鲸鱼女仆 = DeepSeek，橙色向日葵 = Claude，白紫小龙 = GPT，
  黑色猫耳 = Grok，深紫星芒 = Gemini。当前统计范围内有请求的头像为全彩，未使用的淡出，
  悬停可看到名称与状态。
- 第二行：估算人民币费用（例如 `≈ ¥67.12`）、缓存命中率胶囊（例如 `缓存 97.2%`）
  以及当前统计范围徽标（`今日` 或 `近5分` / `近1时` 等）。

**点击头像即可按模型筛选（可多选）**：点一下某个头像，只统计该家族的模型；再点其他头像
可叠加（例如 DeepSeek + Claude），选中项带长春花蓝描边、未选项淡出，再点一次已选中的
头像或选择菜单里的“全部模型”即可取消。筛选状态保存在 `settings.json` 的
`ModelFilter`（例如 `ds,claude`），刷新请求会带上 `&family=ds,claude`，看板 API 只返回
这些家族对应的 totals、by_model 与趋势桶，费用/缓存/请求数明细也随之筛选。右键菜单和托盘
菜单的“模型筛选（可多选）”子菜单提供同样的勾选项。

默认统计范围是 Asia/Shanghai 的今天，可在右键菜单切换为“最近 N 分钟”（默认 5 分钟，
预设 1 / 5 / 10 / 15 / 30 / 60 分钟，“自定义…”可输入 1–1440 的任意分钟数）。
今日模式每 30 秒读取 `http://127.0.0.1:8787/api/usage?start=今天&end=今天`；
最近模式读取 `/api/usage?window=<N>m`（后端按分钟数自动选择 30 秒 / 1 分钟 / 2–10 分钟 /
15 分钟 / 30 分钟 / 1 小时的桶粒度，10 分钟内每 30 秒刷新、1 小时内每 60 秒、更久每 300 秒）。
使用响应中的 `totals.total_tokens`、`totals.cache_hit_rate`、`totals.cost_cny` 和
`by_model`；启用模型筛选时额外附带 `family=<家族列表>` 参数。CNY 金额是估算值，不是供应商账单。组件不会发送固定 `rate` 参数，因此
CC Switch 设置变化后，下一次刷新会自动采用后端解析出的新汇率。紧凑的第二行不额外堆叠
来源文案；将指针停留在金额上可看到 `conversion.usd_to_cny`、CC Switch/备用/覆盖来源、
提供商和回退警告；停留在 Token 或缓存上可看到当前统计范围的请求数、成功率、输入/输出
Token 和缓存读取量（来自 `totals` 的 `request_count`、`success_rate`、`input_tokens`、
`output_tokens`、`cache_read_tokens`，缺省时自动省略）。当前汇率、来源、模式、正在使用
的模型家族与模型筛选（`modelFilter`）也会写入组件 `runtime.json` 并输出到 `widget.log`，
供只读核验。

在悬浮框上右键可直接打开菜单：固定显示、统计今日、统计最近 N 分钟、最近时长（预设分钟数
与自定义）、模型筛选（可多选：全部模型 / DeepSeek / Claude / GPT / Grok / Gemini）、
立即刷新、打开完整看板、重置位置、退出悬浮框；托盘图标菜单提供同样的选项。
双击悬浮框打开完整看板。鼠标悬停时将恢复到窗口内的停靠位置，移开后自动贴边隐藏。

### 发布、安装与启动

在仓库根目录执行：

```powershell
.\build-widget.bat
.\widget-task.bat install
.\widget-task.bat start
```

对应的直接 PowerShell 发布命令是：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File .\widget\manage-widget.ps1 -Action publish
```

`install` 会注册并启动一个隐藏的当前用户级生命周期监督任务；如果 `cc-switch.exe`
已在运行，也会立即显示浮动组件。重复执行 `install` 或 `start` 不会创建第二个监督进程
或第二个组件：两个计划任务都使用 `MultipleInstances IgnoreNew`，两个脚本还分别持有
当前用户级命名互斥量。无需管理员权限。

两个计划任务均通过本机 .NET Framework 编译出的 `hidden-launcher.exe` WinExe 启动，
子 PowerShell 使用 `CreateNoWindow` 和隐藏窗口样式运行。看板任务也使用同类 WinExe
启动器，因此自动跟随的生命周期链不会产生 PowerShell、conhost 或终端任务栏窗口。标准
输出与错误写入 `%LOCALAPPDATA%\CCSwitchUsageWidget\logs\hidden-launcher.*.log`，看板
启动器写入 `%LOCALAPPDATA%\CCSwitchDashboard\logs`。

正常启动后，完整看板仍为 `http://127.0.0.1:8787`，浮动组件的入口为发布目录中的
`widget.ps1`。若看板 API 暂时不可用，组件会隐藏启动现有的
`manage-dashboard.ps1 -Action start`；如果仍无法连接，会在同样的两行空间内显示离线状态，
下一次自动或手动刷新会继续尝试。

### 拖动、停靠与固定

- 首次启动默认显示为屏幕右侧居中的浮动窗口；拖到屏幕边缘后进入停靠与自动隐藏流程。
- 在组件任意位置按住左键拖动；拖动不会误触发双击。
- 拖到任意屏幕工作区的左、右、上、下边缘非常近的位置（8 逻辑像素以内，随 DPI 缩放）
  才会停靠，并保留沿边缘的位置；离边缘还有一条缝（超过阈值）时保持自由浮动、不会强制
  吸附。吸附判断使用鼠标释放点、释放点所在显示器的工作区；任务栏上方和跨显示器接缝也会
  进入对应的停靠边。固定显示（置顶）也不会再把窗口强制拉回最近的边。
- 未固定时，停靠后会在指针离开时自动隐藏，只留下约 20 像素的窗口边缘作为抓取区。
  指针进入抓取区后完整显示。
- 托盘勾选“固定显示”后，组件保持完整显示并继续置顶；取消勾选恢复自动隐藏。
- 双击组件打开完整看板。
- WPF 右键菜单和托盘菜单都提供“隐藏悬浮框（看板继续运行）”“显示悬浮框”“完全关闭看板后台”
  “自动跟随 CC Switch”“立即刷新”“打开完整看板”和“重置位置”。原来的模糊“退出悬浮框”
  已移除。
- 位置、屏幕身份、停靠边和固定状态写入
  `%LOCALAPPDATA%\CCSwitchUsageWidget\settings.json`。显示器配置变化后，启动和恢复逻辑
  会重新选择保存的屏幕；若该屏幕已不存在，则回退到主屏并限制在工作区内。

### CC Switch 自动跟随

隐藏任务 `CCSwitchUsageWidgetSupervisor` 使用当前用户登录触发器，只检查真实的
`cc-switch.exe` 桌面进程，不会跟随 Python、浏览器或其他同名不匹配进程。行为如下：

- CC Switch 运行时，监督器确保恰好一个 `CCSwitchUsageWidget` 任务在运行；组件继续按
  已保存的固定或自动隐藏状态显示。
- CC Switch 退出后，监督器在一个轮询周期内停止组件任务并清理残留组件窗口，同时保持自身
  隐藏运行，等待 CC Switch 再次打开。
- 自动跟随默认启用。配置位于
  `%LOCALAPPDATA%\CCSwitchUsageWidget\lifecycle.json`。
- 监督器日志位于 `%LOCALAPPDATA%\CCSwitchUsageWidget\logs\supervisor.log`，当前检测状态位于
  `supervisor-runtime.json`。

显式启用或关闭自动跟随：

```powershell
.\widget-task.bat enable-autofollow
.\widget-task.bat disable-autofollow
```

关闭自动跟随会停止当前组件但保留隐藏监督器，使状态仍可检查；使用 `stop` 可同时停止二者。
旧的 `enable-autostart` / `disable-autostart` 作为兼容别名保留。

### 手动隐藏与完全关闭

只隐藏悬浮框：

```powershell
.\widget-task.bat hide-widget
```

该动作保留看板 Web 服务、隐藏监督器和托盘/组件进程，只隐藏 WPF 表面。生命周期状态中的
`ManualHidden=true` 会阻止自动跟随重新显示组件，即使 CC Switch 仍在运行；状态跨监督器轮询
和组件进程重启持久化。

重新显示：

```powershell
.\widget-task.bat show-widget
```

完全关闭看板后台：

```powershell
.\widget-task.bat full-shutdown
```

该动作先把自动跟随和完全关闭状态持久化，再分别停止 `CCSwitchUsageDashboard`、
`CCSwitchUsageWidgetSupervisor` 和 `CCSwitchUsageWidget` 计划任务并清理对应进程。执行后，
关闭或重新打开 CC Switch 都不会自动启动组件或看板。

需要恢复整套系统时执行：

```powershell
.\dashboard-task.bat start
.\widget-task.bat enable-autofollow
```

### 状态、停止与卸载

手动确保生命周期已启动：

```powershell
.\widget-task.bat start
.\widget-task.bat status
.\widget-task.bat stop
```

若自动跟随已关闭，`start` 会把组件作为手动实例启动；若自动跟随开启而 CC Switch 未运行，
则只启动监督器并等待 CC Switch。

机器可读状态：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File .\widget\manage-widget.ps1 -Action status -Json
```

单独检查监督器和 CC Switch 跟随状态：

```powershell
.\widget-task.bat lifecycle-status
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File .\widget\manage-widget.ps1 -Action lifecycle-status -Json
```

正常状态会同时报告组件任务、监督器和 `cc-switch.exe` 的实际 PID，并给出
`following`、`waiting-for-cc-switch`、`disabled` 等跟随状态。状态还报告
`visibleConsoleWindowCount`、`helperVisibleWindowCount`、`consoleHostProcessCount`
、`visibleWidgetWindowCount` 和生命周期链进程明细；稳定的无窗口状态应为可见终端和可见
helper 窗口均为 `0`，可见 WPF 组件窗口为 `1`。

卸载组件任务但保留设置和发布文件：

```powershell
.\widget-task.bat uninstall
```

同时删除本地设置、发布文件和日志：

```powershell
.\widget-task.bat uninstall --remove-data
```

`stop` 和 `uninstall` 只操作 `CCSwitchUsageWidget` 和
`CCSwitchUsageWidgetSupervisor`，不会停止或删除 `CCSwitchUsageDashboard`，也不会关闭或
重启 CC Switch 本身。只有显式执行 `full-shutdown` 才会同时停止看板后台任务。

## 前台调试

仍可双击 `start-dashboard.bat`，或直接运行：

```powershell
python server.py
```

该模式会占用当前终端，按 `Ctrl+C` 停止，适合开发调试，但不保证在 Orca 清理子进程后继续运行。
手机与电脑连接同一 Wi-Fi 后，可访问启动时打印的局域网 URL。

## 环境变量

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `CCS_DB_PATH` | `~/.cc-switch/cc-switch.db` | CC Switch SQLite 数据库路径 |
| `CCS_SETTINGS_PATH` | `~/.cc-switch/settings.json` | CC Switch 汇率设置文件路径，只读 |
| `CCS_DASHBOARD_HOST` | `0.0.0.0` | 监听地址；默认允许局域网访问 |
| `CCS_DASHBOARD_PORT` | `8787` | HTTP 端口 |

PowerShell 示例：

```powershell
$env:CCS_DASHBOARD_PORT = "8790"
python server.py
```

端口被占用时，服务会明确退出并提示修改 `CCS_DASHBOARD_PORT`。

持久任务使用安装时的固定监听参数，默认 `0.0.0.0:8787`；上述前台环境变量示例只影响直接运行
`python server.py` 的进程。设置用户级 `CCS_DB_PATH` 后，按需任务会继承该用户环境。

## 局域网与防火墙

Windows 首次启动时可能弹出防火墙提示。只应为“专用网络”允许 Python 访问；不要把端口暴露到
公网，也不要在不可信 Wi-Fi 上运行。该服务不包含登录系统，设计前提是可信的本地局域网。

如果手机无法访问：

1. 确认手机与电脑在同一 Wi-Fi。
2. 使用启动窗口打印的局域网 URL，而不是 `127.0.0.1`。
3. 检查 Windows 防火墙是否允许 Python 在专用网络接收连接。
4. 检查路由器是否启用了 AP/客户端隔离。

如需仅供本机访问，可显式绑定回环地址：

```powershell
$env:CCS_DASHBOARD_HOST = "127.0.0.1"
python server.py
```

## 数据语义

- 聚合数据仅来自 `proxy_request_logs`。`usage_daily_rollups` 可能滞后，因此本服务不读取
  该表，也不会把 rollup 与原始日志相加。
- `created_at` 按 Unix 秒解释。每一天的边界固定使用 Asia/Shanghai（UTC+8），不依赖服务器
  或手机操作系统的本地时区。
- API 的 `end` 日期为包含式。内部查询边界是所选结束日期的次日 `00:00:00`（不含）。
- 滚动窗口在单次请求开始时捕获一个 UTC 时间点，并按半开区间 `[start, end)` 查询：
  开始时间包含，结束时间不包含。5 分钟窗口使用十个 30 秒桶，1 小时窗口使用十二个
  5 分钟桶；桶从捕获的滚动起点连续切分，缺失桶补零。
- 成功请求定义为 HTTP `2xx`。成功率在无请求时为 `null`。
- `input_token_semantics = 1` 的记录中，`input_tokens` 已包含缓存 Token；其他语义下，
  输入总量按 `input_tokens + cache_read_tokens + cache_creation_tokens` 计算。响应中的
  `total_tokens` 始终等于规范化后的输入总量加输出 Token，避免重复计数。
- 缓存命中率先聚合分子和分母再计算，不对逐请求命中率取平均。规范化输入大于零时，
  `cache_hit_rate = cache_read_tokens / input_tokens`；无输入时为 `null`。
- USD 金额来自日志中的 `total_cost_usd`。CNY 金额仅是按汇率换算的估算值，不代表供应商
  实际账单。未显式传入 `rate` 时，后端在每次 `/api/meta` 和 `/api/usage` 请求时重新读取
  CC Switch `usageDisplay`：`auto` 使用自动汇率，`manual` 使用手动汇率，并兼容
  4.0.60 的 camelCase/nested map 序列化形式以及 snake_case 字段。
- CC Switch 设置缺失、不可读、JSON 损坏、字段缺失或汇率不是有限正数/超出
  USD/CNY 合理范围 `0.01` 到 `100` 时，API 不会报 500，也不会把结果标成 CC Switch 来源；
  会使用内存中上一次有效汇率（`fallback/last-known`），否则使用 `7.20` 默认值
  （`fallback/default`）。
  设置文件没有写入，也没有汇率刷新线程或外部网络请求。
- API 最多接受连续 366 天的范围，并拒绝格式错误、1970 年以前、反向、未来结束日期和无效汇率。
- 浏览器不再自动发送旧版持久化的 `7.2`。只有用户点击“应用覆盖”后才会把显式 `rate`
  参数发送给 API；点击“恢复 CC Switch”会清除覆盖并重新走服务端默认汇率。

## 只读设计

- SQLite 连接使用 URI `mode=ro`，并额外启用 `PRAGMA query_only=ON`。
- 服务没有写入接口。`POST`、`PUT`、`PATCH` 和 `DELETE` 返回 `405`。
- API 只返回聚合后的日期、模型、客户端和费用信息，不返回提示词、会话 ID 或原始请求负载。
- 浏览器不会收到 SQLite 路径或服务器内部堆栈。

## API

所有接口来自同一源，且只支持 `GET`。

### `GET /api/health`

返回数据库是否可用、连接是否只读、服务器时间和版本。

### `GET /api/meta`

返回可用日期范围、最新请求时间、数据库修改时间、总请求数和当前默认汇率。

- 兼容字段 `default_rate`：当前解析出的 USD/CNY 数值。
- `rate`：包含 `usd_to_cny`、`rate_source`（`cc-switch`、`fallback` 或 `request`）、
  `rate_state`（如 `auto`、`manual`、`default`、`last-known`）、`rate_reason`、
  `rate_warning`、`rate_provider`、`rate_fetched_at_ms` 和设置文件修改时间。

### 日历范围：`GET /api/usage?start=YYYY-MM-DD&end=YYYY-MM-DD`

示例：

```powershell
Invoke-RestMethod `
  "http://127.0.0.1:8787/api/usage?start=2026-12-27&end=2026-12-27"
```

主要字段：

- `range`: 包含式日期、上海时间边界和天数。
- `conversion`: 使用的 USD 到 CNY 汇率及与 `/api/meta.rate` 相同的来源/状态元数据。
- `totals`: 请求、成功、Token 和费用汇总。
- `by_model`: 默认按 USD 成本降序的模型明细，包含 `cache_read_tokens` 和
  `cache_hit_rate`；前端可按总 Token 即时切换排序。
- `by_app_type`: 客户端汇总。
- `daily`: 补齐范围内零数据日期的每日序列。
- `freshness`: 当前范围内的最新请求时间与数据库修改时间。

### 滚动窗口：`GET /api/usage?window=5m`

`window` 支持 `5m`、`1h` 以及 1 到 1440 分钟的 `<N>m`（例如 `15m`、`60m`），不能与
`start` 或 `end` 同时使用。无效窗口返回 `400 invalid_window`，参数冲突返回
`400 conflicting_parameters`。

### 模型家族筛选：`family=ds,claude`

`/api/usage` 的日历模式与滚动模式都支持可选的 `family` 参数，取值为 `ds`（DeepSeek）、
`claude`、`gpt`、`grok`、`gemini`，可用逗号分隔多选（也接受 `deepseek` 别名与 `all`
表示全部）。模型名匹配规则：包含 `claude` → claude；包含 `deepseek`、等于 `ds` 或以
`ds-` / `ds_` 开头 → ds；包含 `gpt` / `codex` / `chatgpt` / `openai` → gpt；包含
`grok` → grok；包含 `gemini` → gemini（按此优先级取第一个命中的家族）；其他模型不归入
任何家族。响应中的 `filter.model_families` 回显生效的家族列表（全部时为 `[]`），
`totals`、`by_model`、`by_app_type`、`daily` / `trend.buckets` 都只包含筛选后的记录。
无效家族返回 `400 invalid_family`。

```powershell
Invoke-RestMethod "http://127.0.0.1:8787/api/usage?window=5m"
```

滚动响应使用 `mode: "rolling"`，并提供：

- `range.start_at` 与 `range.end_exclusive`: 单次捕获的滚动边界。
- `range.bucket_seconds`、`bucket_count`、`auto_refresh_seconds`: 桶与刷新元数据。
- `trend.buckets`: 零填充后的 30 秒或 5 分钟序列。

前端在 5 分钟窗口每 30 秒刷新，在 1 小时窗口每 60 秒刷新。标签页隐藏时暂停计时并中止进行中的
实时请求，重新可见时立即刷新并恢复计时；手动刷新仍会重置计时。

显式覆盖仍可用于临时比较或核对：

```powershell
Invoke-RestMethod `
  "http://127.0.0.1:8787/api/usage?window=5m&rate=7.35"
```

此时 `conversion.rate_source` 为 `request`，不会冒充 CC Switch 来源；下一次省略 `rate`
的刷新会重新使用 CC Switch 当前设置。

错误使用统一结构，并返回有用的 4xx 状态：

```json
{
  "error": {
    "code": "reversed_range",
    "message": "开始日期不能晚于结束日期。"
  }
}
```

## 测试

Python 后端测试只使用标准库：

```powershell
python -m unittest discover -s tests -v
```

测试覆盖日期/汇率验证、上海时区边界、包含式结束日期、日期补齐、Token 语义、模型/客户端/
每日聚合、聚合缓存命中率、5 分钟/1 小时滚动边界、滚动桶零填充、窗口参数验证、HTTP 错误、
API 健康检查、SQLite 写入拒绝、CC Switch 自动/手动汇率、两种设置键名格式、设置热更新、
缺失/损坏/不可读设置、零/NaN/越界汇率、上次有效值与默认值回退、显式覆盖优先级，以及持久
启动脚本的 Task Scheduler 配置校验。

浮动组件的格式化、JSON 解析、四边停靠几何、设置持久化、屏幕丢失恢复和两行回退状态也由
同一 Python 测试发现流程执行：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File .\tests\widget_common_test.ps1
```

实际拖动验证使用 Win32 鼠标输入把窗口依次拖向左、上、下、右四个工作区边缘，等待每次
自动隐藏，并再次从边缘抓取区唤醒：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File .\tests\verify_widget_docking.ps1
```

结果写入 `verification/widget-docking-result.json`，同时刷新桌面截图。

监督器状态机使用独立状态目录和可注入进程名验证，不会读取或停止真实 CC Switch：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File .\tests\verify_widget_lifecycle.ps1
```

结果写入 `verification/widget-lifecycle-result.json`。

真实隐藏/显示/完全关闭/恢复流程由本地 Scheduled Task 状态转换验证：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File .\tests\verify_widget_visibility.ps1
```

结果写入 `verification/widget-visibility-result.json`。该脚本不关闭 CC Switch。

上面的注入生命周期验证同时检查隐藏启动器与子监督器的主窗口句柄均为 `0`，并在目标进程启动/退出前后
比较系统可见控制台窗口数量，确保注入流程不会新增终端窗口或任务栏条目。

金额/Token 排序使用 Playwright 浏览器测试（Node.js 18 或更高版本）。开发依赖仅用于测试，
不影响服务运行时：

```powershell
npm install
python server.py
npm run test:browser -- http://127.0.0.1:8787
```

浏览器回归还会预置旧版 `7.2` 本地值，确认默认请求不再包含 `rate`，并验证页面显示
CC Switch 来源、显式覆盖请求和“恢复 CC Switch”流程。

浏览器测试会验证两种滚动窗口、默认金额排序、总 Token 排序、排名/占比/进度条切换、缓存指标
展示、30/60 秒自动刷新、周期切换计时重置、隐藏页暂停/恢复、手机与桌面布局、控制台和网络
错误，并生成下方截图。

## 验证截图

- 手机 390×844 首屏：`verification/mobile-viewport.png`
- 手机完整页面：`verification/mobile.png`
- 桌面 1440 宽度完整页面：`verification/desktop.png`
- 手机模型排序与缓存指标：`verification/model-sort-mobile.png`
- 桌面模型排序与缓存指标：`verification/model-sort-desktop.png`
- 手机最近 5 分钟滚动窗口：`verification/rolling-5m-mobile.png`
- 桌面最近 1 小时滚动窗口：`verification/rolling-1h-desktop.png`
- 浮动组件置顶覆盖在桌面窗口上：`verification/widget-desktop-over-window.png`
- 紧凑 HUD 近景：`verification/widget-compact-closeup.png`
- 悬浮框多模型筛选：`verification/widget-filter-multi.png`
- 浮动组件自动隐藏后的完整桌面：`verification/widget-desktop-auto-hidden.png`
- 右边缘自动隐藏抓取区特写：`verification/widget-auto-hidden-right.png`
- 四边 Win32 拖动与自动隐藏结果：`verification/widget-docking-result.json`
- 监督器状态机与单实例结果：`verification/widget-lifecycle-result.json`
- 隐藏/显示/完全关闭/恢复结果：`verification/widget-visibility-result.json`

## 项目结构

```text
server.py                 HTTP 服务、验证和 SQLite 聚合
start-dashboard.bat       Windows 一键启动
frontend/index.html       页面结构
frontend/styles.css       移动端优先样式
frontend/app.js           交互、格式化和本地 SVG 图表
tests/test_server.py      自动化测试
tests/browser_sort_test.js 缓存指标与模型排序浏览器测试
tests/test_launcher_scripts.py 持久启动脚本测试
package.json              Playwright 开发依赖与浏览器测试命令
dashboard-task.bat        安装/启动/状态/停止/卸载入口
manage-dashboard.ps1      Task Scheduler 与隐藏服务包装器
widget-task.bat           浮动组件安装/启动/状态/停止/卸载入口
build-widget.bat          浮动组件本地发布入口
widget/widget.ps1         WPF 浮动窗口、托盘、拖动、停靠和刷新
widget/widget-common.ps1  格式化、API 解析、设置和屏幕几何
widget/hidden-launcher.cs WinExe/CreateNoWindow 生命周期启动器
widget/lifecycle-common.ps1 CC Switch 自动跟随配置与状态机
widget/widget-supervisor.ps1 隐藏的 CC Switch 生命周期监督器
widget/manage-widget.ps1  独立 Scheduled Task 与本地发布管理
tests/widget_common_test.ps1 浮动组件单元测试
tests/verify_widget_docking.ps1 四边 Win32 拖动与截图验证
tests/verify_widget_lifecycle.ps1 监督器与单实例验证
tests/verify_widget_visibility.ps1 隐藏、完整关闭与恢复验证
tests/test_widget.py      Python 测试发现包装器
verification/             手机与桌面浏览器截图
```
