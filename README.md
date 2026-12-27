# CC Switch 用量仪表盘

一个仅供本机与可信局域网使用的 CC Switch 用量仪表盘。它直接读取
`~/.cc-switch/cc-switch.db`，按 Asia/Shanghai 日期展示 Token 用量、请求状态和
估算费用，不要求复制数据库。

前后端均为本地资源，无 CDN、无前端构建步骤。Windows 上只需要 Python 3.9 或更高版本。

## 功能

- 今天、最近 7 天、最近 30 天、本月和自定义日期范围。
- 最近 5 分钟和最近 1 小时滚动窗口，使用分钟级趋势并自动刷新。
- 突出显示估算 CNY 费用，同时保留数据库中的 USD 原始估算。
- 请求数、成功率、输入/输出/缓存读取/总 Token 指标。
- 模型明细展示缓存命中率与缓存读取量，并可在“按金额”和“按总 Token”之间排序。
- 排名、占比和进度条会随模型排序指标同步切换。
- 可在浏览器中修改并持久化的 USD 到 CNY 汇率。
- 移动端优先布局，无横向滚动；SVG 图表无需悬停，并适配减少动画设置。
- 加载、空数据、参数错误和数据库连接错误状态。

## 快速启动

1. 确认 CC Switch 已运行并已产生请求日志。
2. 双击 `start-dashboard.bat`，或在 PowerShell 中运行：

```powershell
python server.py
```

默认监听 `0.0.0.0:8787`。启动窗口会打印：

- 桌面 URL，例如 `http://127.0.0.1:8787`
- 一个或多个局域网 URL，例如 `http://192.168.1.20:8787`

手机与电脑连接同一 Wi-Fi 后，在手机浏览器打开局域网 URL。按 `Ctrl+C` 停止服务。

## 环境变量

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `CCS_DB_PATH` | `~/.cc-switch/cc-switch.db` | CC Switch SQLite 数据库路径 |
| `CCS_DASHBOARD_HOST` | `0.0.0.0` | 监听地址；默认允许局域网访问 |
| `CCS_DASHBOARD_PORT` | `8787` | HTTP 端口 |

PowerShell 示例：

```powershell
$env:CCS_DASHBOARD_PORT = "8790"
python server.py
```

端口被占用时，服务会明确退出并提示修改 `CCS_DASHBOARD_PORT`。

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
- USD 金额来自日志中的 `total_cost_usd`。CNY 金额仅是按用户汇率换算的估算值，不代表供应商
  实际账单。默认固定汇率为 `7.20`。
- API 最多接受连续 366 天的范围，并拒绝格式错误、1970 年以前、反向、未来结束日期和无效汇率。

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

返回可用日期范围、最新请求时间、数据库修改时间、总请求数和默认汇率。

### 日历范围：`GET /api/usage?start=YYYY-MM-DD&end=YYYY-MM-DD&rate=7.2`

示例：

```powershell
Invoke-RestMethod `
  "http://127.0.0.1:8787/api/usage?start=2026-12-27&end=2026-12-27&rate=7.2"
```

主要字段：

- `range`: 包含式日期、上海时间边界和天数。
- `conversion`: 使用的 USD 到 CNY 汇率。
- `totals`: 请求、成功、Token 和费用汇总。
- `by_model`: 默认按 USD 成本降序的模型明细，包含 `cache_read_tokens` 和
  `cache_hit_rate`；前端可按总 Token 即时切换排序。
- `by_app_type`: 客户端汇总。
- `daily`: 补齐范围内零数据日期的每日序列。
- `freshness`: 当前范围内的最新请求时间与数据库修改时间。

### 滚动窗口：`GET /api/usage?window=5m&rate=7.2`

`window` 严格支持 `5m` 和 `1h`，不能与 `start` 或 `end` 同时使用。无效窗口返回
`400 invalid_window`，参数冲突返回 `400 conflicting_parameters`。

```powershell
Invoke-RestMethod "http://127.0.0.1:8787/api/usage?window=5m&rate=7.2"
```

滚动响应使用 `mode: "rolling"`，并提供：

- `range.start_at` 与 `range.end_exclusive`: 单次捕获的滚动边界。
- `range.bucket_seconds`、`bucket_count`、`auto_refresh_seconds`: 桶与刷新元数据。
- `trend.buckets`: 零填充后的 30 秒或 5 分钟序列。

前端在 5 分钟窗口每 30 秒刷新，在 1 小时窗口每 60 秒刷新。标签页隐藏时暂停计时并中止进行中的
实时请求，重新可见时立即刷新并恢复计时；手动刷新仍会重置计时。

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
API 健康检查和 SQLite 写入拒绝。

金额/Token 排序使用 Playwright 浏览器测试（Node.js 18 或更高版本）。开发依赖仅用于测试，
不影响服务运行时：

```powershell
npm install
python server.py
npm run test:browser -- http://127.0.0.1:8787
```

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

## 项目结构

```text
server.py                 HTTP 服务、验证和 SQLite 聚合
start-dashboard.bat       Windows 一键启动
frontend/index.html       页面结构
frontend/styles.css       移动端优先样式
frontend/app.js           交互、格式化和本地 SVG 图表
tests/test_server.py      自动化测试
tests/browser_sort_test.js 缓存指标与模型排序浏览器测试
package.json              Playwright 开发依赖与浏览器测试命令
verification/             手机与桌面浏览器截图
```
