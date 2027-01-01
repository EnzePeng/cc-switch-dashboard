(() => {
  "use strict";

  const TIMEZONE = "Asia/Shanghai";
  const RATE_OVERRIDE_STORAGE_KEY = "cc-switch-dashboard-manual-rate-override-v1";
  const MAX_RANGE_DAYS = 366;
  const MIN_RATE = 0.0001;
  const MAX_RATE = 1000;
  const DATE_PATTERN = /^\d{4}-\d{2}-\d{2}$/;
  const ROLLING_PERIODS = {
    "5m": { autoRefreshSeconds: 30, durationSeconds: 300 },
    "1h": { autoRefreshSeconds: 60, durationSeconds: 3600 },
  };
  const integerFormatter = new Intl.NumberFormat("zh-CN", { maximumFractionDigits: 0 });

  const dom = {
    connectionPill: document.getElementById("connection-pill"),
    connectionStatus: document.getElementById("connection-status"),
    periodButtons: document.getElementById("period-buttons"),
    refreshButton: document.getElementById("refresh-button"),
    customForm: document.getElementById("custom-form"),
    customStart: document.getElementById("custom-start"),
    customEnd: document.getElementById("custom-end"),
    customError: document.getElementById("custom-error"),
    initialLoading: document.getElementById("initial-loading"),
    initialError: document.getElementById("initial-error"),
    initialErrorMessage: document.getElementById("initial-error-message"),
    initialRetry: document.getElementById("initial-retry"),
    content: document.getElementById("dashboard-content"),
    periodLabel: document.getElementById("period-label"),
    rangeHeading: document.getElementById("range-heading"),
    rangeDates: document.getElementById("range-dates"),
    rangeState: document.getElementById("range-state"),
    freshnessText: document.getElementById("freshness-text"),
    totalCny: document.getElementById("total-cny"),
    totalUsd: document.getElementById("total-usd"),
    metricRequests: document.getElementById("metric-requests"),
    metricRequestsDetail: document.getElementById("metric-requests-detail"),
    metricSuccess: document.getElementById("metric-success"),
    metricSuccessDetail: document.getElementById("metric-success-detail"),
    metricInput: document.getElementById("metric-input"),
    metricOutput: document.getElementById("metric-output"),
    metricOutputDetail: document.getElementById("metric-output-detail"),
    metricCache: document.getElementById("metric-cache"),
    metricCacheDetail: document.getElementById("metric-cache-detail"),
    metricTotalTokens: document.getElementById("metric-total-tokens"),
    metricTotalDetail: document.getElementById("metric-total-detail"),
    rateForm: document.getElementById("rate-form"),
    rateInput: document.getElementById("rate-input"),
    rateApply: document.getElementById("rate-apply"),
    rateReset: document.getElementById("rate-reset"),
    rateSource: document.getElementById("rate-source"),
    rateError: document.getElementById("rate-error"),
    boundaryText: document.getElementById("boundary-text"),
    inlineError: document.getElementById("inline-error"),
    inlineErrorMessage: document.getElementById("inline-error-message"),
    inlineRetry: document.getElementById("inline-retry"),
    emptyBanner: document.getElementById("empty-banner"),
    sourceCount: document.getElementById("source-count"),
    sourceList: document.getElementById("source-list"),
    sourceTemplate: document.getElementById("source-row-template"),
    modelCount: document.getElementById("model-count"),
    modelSortLabel: document.getElementById("model-sort-label"),
    modelSortSwitch: document.getElementById("model-sort-switch"),
    modelsPanel: document.querySelector(".models-panel"),
    modelList: document.getElementById("model-list"),
    modelTemplate: document.getElementById("model-row-template"),
    modelsEmpty: document.getElementById("models-empty"),
    trendKicker: document.getElementById("trend-kicker"),
    trendHeading: document.getElementById("trend-heading"),
    trendDetailsSummary: document.getElementById("trend-details-summary"),
    chartWrap: document.getElementById("chart-wrap"),
    trendChart: document.getElementById("trend-chart"),
    dailyList: document.getElementById("daily-list"),
    dailyTemplate: document.getElementById("daily-row-template"),
    generatedAt: document.getElementById("generated-at"),
    toast: document.getElementById("toast"),
  };

  const state = {
    period: "today",
    customStart: "",
    customEnd: "",
    manualRate: null,
    meta: null,
    usage: null,
    today: "",
    modelSortMetric: "cost",
    requestSequence: 0,
    controller: null,
    liveRefreshTimer: null,
    toastTimer: null,
  };

  class ApiError extends Error {
    constructor(message, status, code) {
      super(message);
      this.name = "ApiError";
      this.status = status;
      this.code = code;
    }
  }

  function getShanghaiToday() {
    const parts = new Intl.DateTimeFormat("en-US", {
      timeZone: TIMEZONE,
      year: "numeric",
      month: "2-digit",
      day: "2-digit",
    }).formatToParts(new Date());
    const values = {};
    for (const part of parts) {
      if (part.type !== "literal") {
        values[part.type] = part.value;
      }
    }
    return `${values.year}-${values.month}-${values.day}`;
  }

  function parseDateParts(value) {
    if (!DATE_PATTERN.test(value)) {
      return null;
    }
    const [year, month, day] = value.split("-").map(Number);
    const parsed = new Date(Date.UTC(year, month - 1, day));
    if (
      parsed.getUTCFullYear() !== year ||
      parsed.getUTCMonth() !== month - 1 ||
      parsed.getUTCDate() !== day
    ) {
      return null;
    }
    return { year, month, day, timestamp: parsed.getTime() };
  }

  function addDays(value, amount) {
    const parts = parseDateParts(value);
    if (!parts) {
      return value;
    }
    const shifted = new Date(Date.UTC(parts.year, parts.month - 1, parts.day + amount));
    return shifted.toISOString().slice(0, 10);
  }

  function daysInclusive(start, end) {
    const startParts = parseDateParts(start);
    const endParts = parseDateParts(end);
    if (!startParts || !endParts) {
      return 0;
    }
    return Math.floor((endParts.timestamp - startParts.timestamp) / 86400000) + 1;
  }

  function formatChineseDate(value, forceYear = false) {
    const parts = parseDateParts(value);
    if (!parts) {
      return value;
    }
    const todayYear = Number(state.today.slice(0, 4));
    const yearText = forceYear || parts.year !== todayYear ? `${parts.year}年` : "";
    return `${yearText}${parts.month}月${parts.day}日`;
  }

  function formatRange(start, end) {
    if (start === end) {
      return formatChineseDate(start, true);
    }
    return `${formatChineseDate(start, true)} 至 ${formatChineseDate(end, true)}`;
  }

  function formatMonthDay(value) {
    const parts = parseDateParts(value);
    return parts ? `${parts.month}/${parts.day}` : value;
  }

  function formatDateTime(isoString) {
    if (!isoString) {
      return "暂无";
    }
    const parsed = new Date(isoString);
    if (Number.isNaN(parsed.getTime())) {
      return "暂无";
    }
    return new Intl.DateTimeFormat("zh-CN", {
      timeZone: TIMEZONE,
      month: "numeric",
      day: "numeric",
      hour: "2-digit",
      minute: "2-digit",
      hour12: false,
    }).format(parsed);
  }

  function getShanghaiDateTimeParts(isoString, includeSeconds) {
    if (!isoString) {
      return null;
    }
    const parsed = new Date(isoString);
    if (Number.isNaN(parsed.getTime())) {
      return null;
    }
    const formatter = new Intl.DateTimeFormat("en-US", {
      timeZone: TIMEZONE,
      year: "numeric",
      month: "2-digit",
      day: "2-digit",
      hour: "2-digit",
      minute: "2-digit",
      ...(includeSeconds ? { second: "2-digit" } : {}),
      hourCycle: "h23",
    });
    const values = {};
    for (const part of formatter.formatToParts(parsed)) {
      if (part.type !== "literal") {
        values[part.type] = part.value;
      }
    }
    return values;
  }

  function formatRollingDateTime(isoString, includeSeconds, options = {}) {
    const parts = getShanghaiDateTimeParts(isoString, includeSeconds);
    if (!parts) {
      return "暂无";
    }
    const clock = includeSeconds
      ? `${parts.hour}:${parts.minute}:${parts.second}`
      : `${parts.hour}:${parts.minute}`;
    const month = Number(parts.month);
    const day = Number(parts.day);
    if (options.isoStyle) {
      return `${parts.year}-${parts.month}-${parts.day} ${clock}`;
    }
    const date = options.includeYear
      ? `${parts.year}年${month}月${day}日`
      : `${month}月${day}日`;
    return `${date} ${clock}`;
  }

  function formatRollingRange(range) {
    const includeSeconds = range.window === "5m";
    const startParts = getShanghaiDateTimeParts(range.start_at, includeSeconds);
    const endParts = getShanghaiDateTimeParts(range.end_exclusive, includeSeconds);
    if (!startParts || !endParts) {
      return "滚动时间窗口";
    }
    const sameDate =
      startParts.year === endParts.year &&
      startParts.month === endParts.month &&
      startParts.day === endParts.day;
    const start = formatRollingDateTime(range.start_at, includeSeconds);
    const end = formatRollingDateTime(range.end_exclusive, includeSeconds);
    if (sameDate) {
      return `${start} 至 ${end.slice(end.indexOf(" ") + 1)}`;
    }
    return `${formatRollingDateTime(range.start_at, includeSeconds, { includeYear: true })} 至 ${formatRollingDateTime(range.end_exclusive, includeSeconds, { includeYear: true })}`;
  }

  function formatTimestamp(isoString) {
    if (!isoString) {
      return "未知";
    }
    const parsed = new Date(isoString);
    if (Number.isNaN(parsed.getTime())) {
      return "未知";
    }
    return new Intl.DateTimeFormat("zh-CN", {
      timeZone: TIMEZONE,
      year: "numeric",
      month: "numeric",
      day: "numeric",
      hour: "2-digit",
      minute: "2-digit",
      second: "2-digit",
      hour12: false,
    }).format(parsed);
  }

  function validRate(value) {
    return Number.isFinite(value) && value >= MIN_RATE && value <= MAX_RATE;
  }

  function readStoredRateOverride() {
    try {
      const raw = window.localStorage.getItem(RATE_OVERRIDE_STORAGE_KEY);
      if (raw === null) {
        return null;
      }
      const parsed = Number(raw);
      return validRate(parsed) ? parsed : null;
    } catch (error) {
      return null;
    }
  }

  function storeRateOverride(value) {
    try {
      window.localStorage.setItem(RATE_OVERRIDE_STORAGE_KEY, String(value));
    } catch (error) {
      // The current session still keeps the explicit override when storage is unavailable.
    }
  }

  function clearStoredRateOverride() {
    try {
      window.localStorage.removeItem(RATE_OVERRIDE_STORAGE_KEY);
    } catch (error) {
      // The in-memory override is still cleared when storage is unavailable.
    }
  }

  function rateSourceLabel(metadata) {
    if (metadata?.rate_source === "cc-switch") {
      return metadata.rate_state === "manual"
        ? "CC Switch 手动"
        : "CC Switch 自动";
    }
    if (metadata?.rate_source === "request") {
      return "手动覆盖";
    }
    if (metadata?.rate_source === "fallback") {
      return metadata.rate_state === "last-known"
        ? "备用 · 上次有效"
        : "备用 · 默认";
    }
    return "汇率来源未知";
  }

  function renderRateMetadata(metadata) {
    const displayMetadata = state.manualRate === null
      ? metadata
      : {
          usd_to_cny: state.manualRate,
          rate_source: "request",
          rate_state: "explicit",
        };
    const value = Number(displayMetadata?.usd_to_cny);
    if (
      state.manualRate === null &&
      validRate(value) &&
      document.activeElement !== dom.rateInput
    ) {
      dom.rateInput.value = String(value);
    }

    dom.rateSource.textContent = rateSourceLabel(displayMetadata);
    dom.rateSource.dataset.source = displayMetadata?.rate_source || "unknown";
    dom.rateSource.classList.toggle("is-fallback", displayMetadata?.rate_source === "fallback");
    dom.rateSource.classList.toggle("is-override", displayMetadata?.rate_source === "request");
    const details = [
      displayMetadata?.rate_provider ? `来源服务 ${displayMetadata.rate_provider}` : "",
      displayMetadata?.rate_warning || "",
    ].filter(Boolean);
    dom.rateSource.title = details.join("；");
    dom.rateReset.hidden = state.manualRate === null;
    dom.rateApply.textContent = state.manualRate === null ? "应用覆盖" : "更新覆盖";
  }

  function isRollingPeriod(period = state.period) {
    return Object.prototype.hasOwnProperty.call(ROLLING_PERIODS, period);
  }

  function presetRange(period) {
    if (period === "today") {
      return { start: state.today, end: state.today };
    }
    if (period === "7d") {
      return { start: addDays(state.today, -6), end: state.today };
    }
    if (period === "30d") {
      return { start: addDays(state.today, -29), end: state.today };
    }
    if (period === "month") {
      return { start: `${state.today.slice(0, 7)}-01`, end: state.today };
    }
    return { start: state.customStart, end: state.customEnd };
  }

  function periodName(period) {
    return {
      "5m": "最近 5 分钟",
      "1h": "最近 1 小时",
      today: "今天",
      "7d": "最近 7 天",
      "30d": "最近 30 天",
      month: "本月",
      custom: "自定义区间",
    }[period];
  }

  function setConnection(mode, text) {
    dom.connectionPill.classList.toggle("is-connected", mode === "connected");
    dom.connectionPill.classList.toggle("is-error", mode === "error");
    dom.connectionStatus.textContent = text;
  }

  function setRefreshBusy(busy, subtle = false) {
    dom.refreshButton.classList.toggle("is-spinning", busy);
    dom.refreshButton.setAttribute("aria-busy", busy ? "true" : "false");
    dom.content.setAttribute("aria-busy", busy ? "true" : "false");
    dom.content.classList.toggle("is-refreshing", busy && !subtle);
  }

  function stopLiveRefresh() {
    if (state.liveRefreshTimer !== null) {
      window.clearTimeout(state.liveRefreshTimer);
      state.liveRefreshTimer = null;
    }
  }

  function scheduleLiveRefresh() {
    stopLiveRefresh();
    if (!isRollingPeriod() || document.hidden || !state.usage) {
      return;
    }
    const rangeSeconds = Number(state.usage.range?.auto_refresh_seconds);
    const configuredSeconds = ROLLING_PERIODS[state.period].autoRefreshSeconds;
    const refreshSeconds = Number.isFinite(rangeSeconds) && rangeSeconds > 0
      ? rangeSeconds
      : configuredSeconds;
    state.liveRefreshTimer = window.setTimeout(async () => {
      state.liveRefreshTimer = null;
      if (!isRollingPeriod() || document.hidden) {
        return;
      }
      await requestUsage({ auto: true });
    }, refreshSeconds * 1000);
  }

  function showInitialLoading() {
    dom.initialError.hidden = true;
    dom.content.hidden = true;
    dom.initialLoading.hidden = false;
    dom.initialLoading.setAttribute("aria-busy", "true");
  }

  function showInitialError(message) {
    dom.initialLoading.hidden = true;
    dom.content.hidden = true;
    dom.initialError.hidden = false;
    dom.initialErrorMessage.textContent = message;
    dom.initialLoading.setAttribute("aria-busy", "false");
    setConnection("error", "连接异常");
  }

  function hideInitialStates() {
    dom.initialLoading.hidden = true;
    dom.initialError.hidden = true;
    dom.initialLoading.setAttribute("aria-busy", "false");
    dom.content.hidden = false;
  }

  function showInlineError(message) {
    dom.inlineErrorMessage.textContent = message;
    dom.inlineError.hidden = false;
  }

  function clearInlineError() {
    dom.inlineError.hidden = true;
  }

  function setFieldError(element, message) {
    element.textContent = message || "";
    element.hidden = !message;
  }

  function showToast(message) {
    window.clearTimeout(state.toastTimer);
    dom.toast.textContent = message;
    dom.toast.hidden = false;
    state.toastTimer = window.setTimeout(() => {
      dom.toast.hidden = true;
    }, 2400);
  }

  function apiMessage(error) {
    if (error instanceof ApiError) {
      return error.message;
    }
    if (error instanceof TypeError) {
      return "无法连接到本地服务，请确认启动窗口仍在运行。";
    }
    return "读取用量时发生意外错误，请稍后重试。";
  }

  async function apiJson(path, options = {}) {
    const response = await fetch(path, {
      cache: "no-store",
      headers: { Accept: "application/json" },
      ...options,
    });
    let payload = null;
    try {
      payload = await response.json();
    } catch (error) {
      payload = null;
    }
    if (!response.ok) {
      const message = payload?.error?.message || `请求失败（HTTP ${response.status}）。`;
      const code = payload?.error?.code || "http_error";
      throw new ApiError(message, response.status, code);
    }
    return payload;
  }

  function updateCustomInputBounds() {
    dom.customStart.max = state.today;
    dom.customEnd.max = state.today;
    dom.customStart.min = "1970-01-01";
    dom.customEnd.min = "1970-01-01";
    if (dom.customStart.value) {
      dom.customEnd.min = dom.customStart.value;
    }
    if (dom.customEnd.value) {
      dom.customStart.max = dom.customEnd.value < state.today ? dom.customEnd.value : state.today;
    }
  }

  function validateCustomDates(start, end) {
    if (!parseDateParts(start) || !parseDateParts(end)) {
      return "请选择有效的开始日期和结束日期。";
    }
    if (start > end) {
      return "开始日期不能晚于结束日期。";
    }
    if (end > state.today) {
      return "结束日期不能晚于今天。";
    }
    if (daysInclusive(start, end) > MAX_RANGE_DAYS) {
      return `日期范围不能超过 ${MAX_RANGE_DAYS} 天。`;
    }
    return "";
  }

  function setPeriod(period, shouldLoad = true) {
    stopLiveRefresh();
    state.period = period;
    for (const button of dom.periodButtons.querySelectorAll("[data-period]")) {
      const active = button.dataset.period === period;
      button.classList.toggle("is-active", active);
      button.setAttribute("aria-pressed", active ? "true" : "false");
    }
    dom.customForm.hidden = period !== "custom";
    if (period === "custom") {
      dom.customStart.value = state.customStart;
      dom.customEnd.value = state.customEnd;
      updateCustomInputBounds();
    }
    if (shouldLoad) {
      requestUsage({ initial: !state.usage });
    }
  }

  async function loadMeta() {
    const meta = await apiJson("/api/meta");
    state.meta = meta;
    renderRateMetadata(
      meta.rate || {
        usd_to_cny: meta.default_rate,
        rate_source: "fallback",
        rate_state: "default",
      },
    );
    return meta;
  }

  async function requestUsage(options = {}) {
    const initial = Boolean(options.initial);
    const rolling = isRollingPeriod();
    let range = null;
    if (!rolling) {
      range = presetRange(state.period);
      const rangeError = validateCustomDates(range.start, range.end);
      if (rangeError && state.period === "custom") {
        setFieldError(dom.customError, rangeError);
        return false;
      }
    }

    state.requestSequence += 1;
    const sequence = state.requestSequence;
    if (state.controller) {
      state.controller.abort();
    }
    state.controller = new AbortController();

    if (initial) {
      showInitialLoading();
    } else {
      setRefreshBusy(true, Boolean(options.auto));
    }

    const params = new URLSearchParams();
    if (rolling) {
      params.set("window", state.period);
    } else {
      params.set("start", range.start);
      params.set("end", range.end);
    }
    if (state.manualRate !== null) {
      params.set("rate", String(state.manualRate));
    }

    try {
      const usage = await apiJson(`/api/usage?${params.toString()}`, {
        signal: state.controller.signal,
      });
      if (sequence !== state.requestSequence) {
        return false;
      }
      state.usage = usage;
      hideInitialStates();
      clearInlineError();
      renderUsage(usage);
      setConnection("connected", "本地只读");
      if (options.notify) {
        showToast("数据已刷新");
      }
      return true;
    } catch (error) {
      if (error.name === "AbortError" || sequence !== state.requestSequence) {
        return false;
      }
      const message = apiMessage(error);
      setConnection("error", "连接异常");
      if (initial || !state.usage) {
        showInitialError(message);
      } else {
        showInlineError(`${message} 当前仍显示上一次数据。`);
      }
      return false;
    } finally {
      if (sequence === state.requestSequence) {
        setRefreshBusy(false);
        scheduleLiveRefresh();
      }
    }
  }

  async function initializeDashboard() {
    showInitialLoading();
    let metaError = null;
    try {
      await loadMeta();
    } catch (error) {
      metaError = error;
    }
    const usageLoaded = await requestUsage({ initial: true });
    if (usageLoaded && metaError) {
      showInlineError(`用量已载入，但元数据读取失败：${apiMessage(metaError)}`);
    }
  }

  async function refreshAll() {
    setRefreshBusy(true);
    const [metaResult, usageResult] = await Promise.allSettled([
      loadMeta(),
      requestUsage({ initial: !state.usage }),
    ]);
    setRefreshBusy(false);
    if (metaResult.status === "rejected") {
      if (state.usage) {
        showInlineError(`数据已更新，但元数据读取失败：${apiMessage(metaResult.reason)}`);
      }
      return;
    }
    if (usageResult.status === "fulfilled" && usageResult.value) {
      clearInlineError();
      showToast("数据已刷新");
    }
  }

  function formatFixed(value, digits) {
    if (digits === 0) {
      return value.toFixed(0);
    }
    return value.toFixed(digits).replace(/\.?0+$/, "");
  }

  function formatMoney(value, symbol, options = {}) {
    const zero = options.zero ?? "0.00";
    const numeric = Number(value);
    if (!Number.isFinite(numeric)) {
      return "—";
    }
    const absolute = Math.abs(numeric);
    if (absolute === 0) {
      return `${symbol}${zero}`;
    }
    if (absolute < 0.000001) {
      return `<${symbol}0.000001`;
    }
    let digits;
    if (absolute < 0.0001) {
      digits = 8;
    } else if (absolute < 0.001) {
      digits = 7;
    } else if (absolute < 0.01) {
      digits = 6;
    } else if (absolute < 0.1) {
      digits = 5;
    } else if (absolute < 1) {
      digits = 4;
    } else {
      digits = 2;
    }
    return `${symbol}${formatFixed(numeric, digits)}`;
  }

  function formatPercent(value) {
    if (value === null || value === undefined || !Number.isFinite(Number(value))) {
      return "—";
    }
    const percent = Number(value) * 100;
    if (percent > 0 && percent < 0.1) {
      return "<0.1%";
    }
    return `${formatFixed(percent, 1)}%`;
  }

  function formatShare(value) {
    const numeric = Number(value);
    if (!Number.isFinite(numeric) || numeric <= 0) {
      return "0%";
    }
    const percent = numeric * 100;
    if (percent < 0.1) {
      return "<0.1%";
    }
    return `${formatFixed(percent, 1)}%`;
  }

  function formatTokens(value) {
    const numeric = Number(value);
    if (!Number.isFinite(numeric)) {
      return "—";
    }
    const absolute = Math.abs(numeric);
    if (absolute >= 100000000) {
      return `${formatFixed(numeric / 100000000, 2)}亿`;
    }
    if (absolute >= 10000) {
      return `${formatFixed(numeric / 10000, 1)}万`;
    }
    return integerFormatter.format(numeric);
  }

  function exactTokens(value) {
    return `${integerFormatter.format(Number(value) || 0)} Token`;
  }

  function renderUsage(usage) {
    const totals = usage.totals;
    const rolling = usage.mode === "rolling";
    const requestCount = Number(totals.request_count) || 0;
    const successCount = Number(totals.success_count) || 0;
    const failureCount = Number(totals.failure_count) || 0;
    const inputTokens = Number(totals.input_tokens) || 0;
    const outputTokens = Number(totals.output_tokens) || 0;
    const cacheTokens = Number(totals.cache_read_tokens) || 0;
    const totalTokens = Number(totals.total_tokens) || 0;

    dom.periodLabel.textContent = rolling
      ? `${periodName(state.period)} · 当前滚动窗口`
      : `${periodName(state.period)} · 当前区间`;
    dom.rangeHeading.textContent = periodName(state.period);
    dom.rangeDates.textContent = rolling
      ? formatRollingRange(usage.range)
      : formatRange(usage.range.start_date, usage.range.end_date);
    dom.rangeState.textContent = rolling
      ? (usage.range.window === "5m" ? "5 分钟滚动" : "1 小时滚动")
      : TIMEZONE;
    dom.totalCny.textContent = formatMoney(totals.cost_cny, "¥");
    dom.totalCny.title = `估算 ${formatMoney(totals.cost_cny, "¥")} CNY`;
    dom.totalUsd.textContent = formatMoney(totals.cost_usd, "$");

    dom.metricRequests.textContent = integerFormatter.format(requestCount);
    dom.metricRequestsDetail.textContent = `${integerFormatter.format(successCount)} 成功 · ${integerFormatter.format(failureCount)} 失败`;
    dom.metricSuccess.textContent = formatPercent(totals.success_rate);
    dom.metricSuccessDetail.textContent = requestCount ? `${integerFormatter.format(successCount)} / ${integerFormatter.format(requestCount)} 请求` : "HTTP 2xx";

    dom.metricInput.textContent = formatTokens(inputTokens);
    dom.metricInput.title = exactTokens(inputTokens);
    dom.metricInput.nextElementSibling.textContent = `${integerFormatter.format(inputTokens)} · 含缓存`;
    dom.metricOutput.textContent = formatTokens(outputTokens);
    dom.metricOutput.title = exactTokens(outputTokens);
    dom.metricOutputDetail.textContent = integerFormatter.format(outputTokens);
    dom.metricCache.textContent = formatTokens(cacheTokens);
    dom.metricCache.title = exactTokens(cacheTokens);
    dom.metricCacheDetail.textContent = inputTokens > 0
      ? `${integerFormatter.format(cacheTokens)} · 命中 ${formatPercent(totals.cache_hit_rate)}`
      : integerFormatter.format(cacheTokens);
    dom.metricTotalTokens.textContent = formatTokens(totalTokens);
    dom.metricTotalTokens.title = exactTokens(totalTokens);
    dom.metricTotalDetail.textContent = `${integerFormatter.format(totalTokens)} · 输入 + 输出`;

    const latestRequestAt = usage.freshness?.latest_request_at;
    if (rolling) {
      const includeSeconds = usage.range.window === "5m";
      const refreshSeconds = Number(usage.range.auto_refresh_seconds) || 0;
      dom.freshnessText.textContent = latestRequestAt
        ? `数据更新至 ${formatRollingDateTime(latestRequestAt, includeSeconds)} · 每 ${refreshSeconds} 秒自动刷新`
        : `该区间暂无请求 · 截止 ${formatRollingDateTime(usage.range.end_exclusive, includeSeconds)} · 每 ${refreshSeconds} 秒自动刷新`;
      dom.boundaryText.textContent =
        `时间边界（开始包含，结束不含）：${formatRollingDateTime(usage.range.start_at, includeSeconds, { isoStyle: true })} 至 ${formatRollingDateTime(usage.range.end_exclusive, includeSeconds, { isoStyle: true })}（${TIMEZONE}）`;
    } else {
      dom.freshnessText.textContent = latestRequestAt
        ? `数据更新至 ${formatDateTime(latestRequestAt)}`
        : "该区间暂无数据";
      dom.boundaryText.textContent =
        `时间边界：${usage.range.start_date} 00:00:00 至 ${usage.range.end_date} 23:59:59（${TIMEZONE}）`;
    }

    renderRateMetadata(usage.conversion);
    dom.generatedAt.textContent = `页面生成 ${formatTimestamp(usage.generated_at)}`;
    dom.emptyBanner.hidden = requestCount > 0;
    dom.rateInput.setAttribute("aria-invalid", "false");

    renderSources(usage.by_app_type || []);
    renderModels(usage.by_model || [], totalTokens);
    renderTrend(usage);
  }

  function renderSources(sources) {
    dom.sourceList.replaceChildren();
    dom.sourceCount.textContent = sources.length ? `${sources.length} 个客户端` : "暂无";
    if (!sources.length) {
      const empty = document.createElement("p");
      empty.className = "source-empty";
      empty.textContent = "该时段没有应用记录";
      dom.sourceList.append(empty);
      return;
    }

    const fragment = document.createDocumentFragment();
    for (const source of sources) {
      const node = dom.sourceTemplate.content.firstElementChild.cloneNode(true);
      node.querySelector(".source-name").textContent = source.app_type || "未知客户端";
      node.querySelector(".source-cost").textContent = formatMoney(source.cost_cny, "¥", { zero: "0" });
      const fill = node.querySelector(".share-fill");
      fill.style.setProperty("--share", `${Math.max(0, Math.min(100, Number(source.share) * 100))}%`);
      node.querySelector(".source-meta").textContent =
        `${integerFormatter.format(Number(source.request_count) || 0)} 次请求 · ${formatTokens(source.total_tokens)} Token · 占比 ${formatShare(source.share)}`;
      fragment.append(node);
    }
    dom.sourceList.append(fragment);
  }

  function sortModels(models, metric) {
    return [...models].sort((left, right) => {
      const primary = metric === "tokens"
        ? Number(right.total_tokens) - Number(left.total_tokens)
        : Number(right.cost_cny) - Number(left.cost_cny);
      if (primary !== 0) {
        return primary;
      }
      const requests = Number(right.request_count) - Number(left.request_count);
      if (requests !== 0) {
        return requests;
      }
      return String(left.model || "").localeCompare(String(right.model || ""), "zh-CN");
    });
  }

  function updateModelSortState(metric) {
    state.modelSortMetric = metric;
    const isTokens = metric === "tokens";
    dom.modelSortLabel.textContent = isTokens ? "按总 Token 降序" : "按金额降序";
    dom.modelsPanel.classList.toggle("is-token-sort", isTokens);
    dom.modelsPanel.dataset.sortMetric = metric;
    dom.modelList.setAttribute(
      "aria-label",
      isTokens ? "模型用量，按总 Token 降序" : "模型用量，按金额降序",
    );
    for (const button of dom.modelSortSwitch.querySelectorAll("[data-model-sort]")) {
      const active = button.dataset.modelSort === metric;
      button.classList.toggle("is-active", active);
      button.setAttribute("aria-pressed", active ? "true" : "false");
    }
  }

  function setModelSort(metric) {
    if (metric !== "cost" && metric !== "tokens") {
      return;
    }
    if (state.modelSortMetric === metric) {
      return;
    }
    updateModelSortState(metric);
    if (state.usage) {
      renderModels(state.usage.by_model || [], Number(state.usage.totals.total_tokens) || 0);
    }
  }

  function renderModels(models, totalTokens) {
    dom.modelList.replaceChildren();
    updateModelSortState(state.modelSortMetric);
    dom.modelCount.textContent = models.length ? `${models.length} 个模型` : "暂无";
    dom.modelsEmpty.hidden = models.length > 0;
    if (!models.length) {
      return;
    }

    const sortedModels = sortModels(models, state.modelSortMetric);
    const fragment = document.createDocumentFragment();
    sortedModels.forEach((model, index) => {
      const selectedShare = state.modelSortMetric === "tokens"
        ? (totalTokens > 0 ? (Number(model.total_tokens) || 0) / totalTokens : 0)
        : Number(model.share) || 0;
      const node = dom.modelTemplate.content.firstElementChild.cloneNode(true);
      node.dataset.model = model.model || "";
      node.dataset.share = String(selectedShare);
      node.querySelector(".model-rank").textContent = String(index + 1).padStart(2, "0");
      node.querySelector(".model-name").textContent = model.model || "未知模型";
      node.querySelector(".model-share-label").textContent = `成功率 ${formatPercent(model.success_rate)}`;
      node.querySelector(".model-cost").textContent = formatMoney(model.cost_cny, "¥", { zero: "0" });
      node.querySelector(".model-cost").title = `USD 原始估算 ${formatMoney(model.cost_usd, "$")}`;
      node.querySelector(".model-share").textContent =
        `${state.modelSortMetric === "tokens" ? "Token" : "金额"}占比 ${formatShare(selectedShare)}`;
      node.querySelector(".model-requests").textContent = `${integerFormatter.format(Number(model.request_count) || 0)} 次请求`;
      node.querySelector(".model-tokens").textContent = `${formatTokens(model.total_tokens)} Token`;
      node.querySelector(".model-cache-rate").textContent = `缓存命中 ${formatPercent(model.cache_hit_rate)}`;
      node.querySelector(".model-cache-read").textContent = `读取 ${formatTokens(model.cache_read_tokens)} Token`;
      node.querySelector(".model-cache-read").title = exactTokens(model.cache_read_tokens);
      node.querySelector(".model-share-track span").style.setProperty(
        "--share",
        `${Math.max(0, Math.min(100, selectedShare * 100))}%`,
      );
      fragment.append(node);
    });
    dom.modelList.append(fragment);
  }

  function trendSeries(usage) {
    if (usage.mode === "rolling") {
      return (usage.trend?.buckets || []).map((bucket) => ({
        ...bucket,
        date: bucket.label,
      }));
    }
    return usage.daily || [];
  }

  function renderTrend(usage) {
    const rolling = usage.mode === "rolling";
    const series = trendSeries(usage);
    dom.trendKicker.textContent = rolling
      ? `${usage.trend?.granularity || "分钟"}分桶`
      : "时间序列";
    dom.trendHeading.textContent = rolling ? "分钟级趋势" : "每日趋势";
    dom.trendDetailsSummary.textContent = rolling ? "查看分桶数据" : "查看每日数据";
    renderChart(series, rolling);
    renderDailyList(series);
  }

  function renderDailyList(daily) {
    dom.dailyList.replaceChildren();
    if (!daily.length) {
      const empty = document.createElement("p");
      empty.className = "model-empty";
      empty.textContent = "该时段没有每日数据";
      dom.dailyList.append(empty);
      return;
    }
    const fragment = document.createDocumentFragment();
    for (const day of daily) {
      const node = dom.dailyTemplate.content.firstElementChild.cloneNode(true);
      node.querySelector(".daily-date").textContent = formatMonthDay(day.date);
      node.querySelector(".daily-requests").textContent = `${integerFormatter.format(Number(day.request_count) || 0)} 次`;
      node.querySelector(".daily-tokens").textContent = `${formatTokens(day.total_tokens)} Token`;
      node.querySelector(".daily-cost").textContent = formatMoney(day.cost_cny, "¥", { zero: "0" });
      fragment.append(node);
    }
    dom.dailyList.append(fragment);
  }

  function niceCeiling(value) {
    if (!Number.isFinite(value) || value <= 0) {
      return 1;
    }
    const exponent = Math.floor(Math.log10(value));
    const fraction = value / 10 ** exponent;
    let niceFraction;
    if (fraction <= 1) {
      niceFraction = 1;
    } else if (fraction <= 2) {
      niceFraction = 2;
    } else if (fraction <= 5) {
      niceFraction = 5;
    } else {
      niceFraction = 10;
    }
    return niceFraction * 10 ** exponent;
  }

  function compactAxisMoney(value, maxValue) {
    if (value === 0) {
      return "0";
    }
    if (maxValue < 0.01) {
      return value.toFixed(4);
    }
    if (maxValue < 1) {
      return value.toFixed(2);
    }
    if (value >= 1000) {
      return `${formatFixed(value / 1000, 1)}k`;
    }
    return value.toFixed(value < 10 ? 1 : 0);
  }

  function compactAxisTokens(value) {
    if (value >= 100000000) {
      return `${formatFixed(value / 100000000, 1)}亿`;
    }
    if (value >= 10000) {
      return `${formatFixed(value / 10000, 1)}万`;
    }
    return formatFixed(value, value < 10 ? 1 : 0);
  }

  function svgNode(name, attributes = {}, text = "") {
    const node = document.createElementNS("http://www.w3.org/2000/svg", name);
    for (const [key, value] of Object.entries(attributes)) {
      node.setAttribute(key, String(value));
    }
    if (text) {
      node.textContent = text;
    }
    return node;
  }

  function renderChart(daily, rolling = false) {
    const width = Math.max(300, Math.floor(dom.chartWrap.clientWidth - 10));
    const height = width < 480 ? 258 : 280;
    const margin = { left: 52, right: 10 };
    const topY = 28;
    const topHeight = width < 480 ? 84 : 92;
    const bottomY = width < 480 ? 145 : 154;
    const bottomHeight = height - bottomY - 24;
    const plotWidth = width - margin.left - margin.right;

    dom.trendChart.setAttribute("viewBox", `0 0 ${width} ${height}`);
    dom.trendChart.replaceChildren();

    const title = svgNode(
      "title",
      { id: "trend-chart-title" },
      rolling ? "滚动窗口费用与 Token 趋势" : "每日费用与 Token 趋势",
    );
    const description = svgNode(
      "desc",
      { id: "trend-chart-desc" },
      daily.length
        ? rolling
          ? "费用显示在上方柱状图，Token 显示在下方折线图。所有数值与时间标签均直接标注，无需悬停。"
          : "费用显示在上方柱状图，Token 显示在下方折线图。所有数值与日期均直接标注，无需悬停。"
        : rolling
          ? "所选滚动窗口没有趋势数据。"
          : "所选时段没有每日数据。",
    );
    dom.trendChart.append(title, description);

    const chartGradient = (id, from, to) => {
      const gradient = svgNode("linearGradient", { id, x1: 0, y1: 0, x2: 0, y2: 1 });
      gradient.append(
        svgNode("stop", { offset: "0%", "stop-color": from }),
        svgNode("stop", { offset: "100%", "stop-color": to }),
      );
      return gradient;
    };
    const defs = svgNode("defs", {});
    defs.append(
      chartGradient("cost-bar-fill", "#ffb890", "#ff8f74"),
      chartGradient("cost-bar-muted", "#ffe0d2", "#ffcdb9"),
      chartGradient("token-area-fill", "rgba(108,125,240,0.26)", "rgba(108,125,240,0.02)"),
    );
    dom.trendChart.append(defs);

    if (!daily.length) {
      dom.trendChart.append(
        svgNode(
          "text",
          {
            x: width / 2,
            y: height / 2,
            "text-anchor": "middle",
            fill: "#8a8fb8",
            "font-size": 12,
          },
          "暂无每日数据",
        ),
      );
      return;
    }

    const maxCostRaw = Math.max(...daily.map((day) => Number(day.cost_cny) || 0), 0);
    const maxTokensRaw = Math.max(...daily.map((day) => Number(day.total_tokens) || 0), 0);
    const maxCost = niceCeiling(maxCostRaw || 1);
    const maxTokens = niceCeiling(maxTokensRaw || 1);
    const band = plotWidth / daily.length;
    const barWidth = Math.max(1, Math.min(22, band * 0.58));
    const centerX = (index) => margin.left + band * index + band / 2;
    const costY = (value) => topY + topHeight - (value / maxCost) * topHeight;
    const tokenY = (value) => bottomY + bottomHeight - (value / maxTokens) * bottomHeight;

    dom.trendChart.append(
      svgNode("text", {
        x: 10,
        y: 16,
        fill: "#e87456",
        "font-size": 10,
        "font-weight": 750,
      }, "费用 CNY"),
      svgNode("text", {
        x: 10,
        y: bottomY - 14,
        fill: "#5160dd",
        "font-size": 10,
        "font-weight": 750,
      }, "Token"),
    );

    for (const ratio of [0, 0.5, 1]) {
      const y = topY + topHeight - topHeight * ratio;
      dom.trendChart.append(
        svgNode("line", {
          x1: margin.left,
          y1: y,
          x2: width - margin.right,
          y2: y,
          stroke: "#ece7fb",
          "stroke-width": 1,
          "stroke-dasharray": ratio === 0 ? "none" : "3 4",
        }),
        svgNode("text", {
          x: margin.left - 7,
          y: y + 3,
          "text-anchor": "end",
          fill: "#8a8fb8",
          "font-size": 9,
        }, compactAxisMoney(maxCost * ratio, maxCost)),
      );
    }

    for (const ratio of [0, 0.5, 1]) {
      const y = bottomY + bottomHeight - bottomHeight * ratio;
      dom.trendChart.append(
        svgNode("line", {
          x1: margin.left,
          y1: y,
          x2: width - margin.right,
          y2: y,
          stroke: "#ece7fb",
          "stroke-width": 1,
          "stroke-dasharray": ratio === 0 ? "none" : "3 4",
        }),
        svgNode("text", {
          x: margin.left - 7,
          y: y + 3,
          "text-anchor": "end",
          fill: "#8a8fb8",
          "font-size": 9,
        }, compactAxisTokens(maxTokens * ratio)),
      );
    }

    for (let index = 0; index < daily.length; index += 1) {
      const day = daily[index];
      const cost = Number(day.cost_cny) || 0;
      const count = Number(day.request_count) || 0;
      if (cost > 0) {
        const y = costY(cost);
        dom.trendChart.append(
          svgNode("rect", {
            x: centerX(index) - barWidth / 2,
            y,
            width: barWidth,
            height: Math.max(1, topY + topHeight - y),
            rx: Math.min(5, barWidth / 2),
            fill: count > 0 ? "url(#cost-bar-fill)" : "url(#cost-bar-muted)",
          }),
        );
      }
    }

    const points = daily.map((day, index) => ({
      x: centerX(index),
      y: tokenY(Number(day.total_tokens) || 0),
    }));
    if (points.length > 1) {
      const linePath = points.map((point, index) => `${index === 0 ? "M" : "L"}${point.x},${point.y}`).join(" ");
      const areaBase = bottomY + bottomHeight;
      const areaPath = `${linePath} L${points[points.length - 1].x},${areaBase} L${points[0].x},${areaBase} Z`;
      dom.trendChart.append(
        svgNode("path", {
          d: areaPath,
          fill: "url(#token-area-fill)",
          stroke: "none",
        }),
        svgNode("path", {
          d: linePath,
          fill: "none",
          stroke: "#6c7df0",
          "stroke-width": 2.4,
          "stroke-linejoin": "round",
          "stroke-linecap": "round",
        }),
      );
    }
    for (const point of points) {
      dom.trendChart.append(
        svgNode("circle", {
          cx: point.x,
          cy: point.y,
          r: daily.length <= 31 ? 2.6 : 1.4,
          fill: "#6c7df0",
          stroke: "#ffffff",
          "stroke-width": daily.length <= 31 ? 1.4 : 0,
        }),
      );
    }

    const labelIndexes = new Set();
    const targetLabels = width < 480 ? 5 : 7;
    const step = Math.max(1, Math.ceil(daily.length / targetLabels));
    for (let index = 0; index < daily.length; index += step) {
      labelIndexes.add(index);
    }
    const lastIndex = daily.length - 1;
    const previousLast = Math.max(...labelIndexes);
    if (lastIndex - previousLast < Math.max(2, step)) {
      labelIndexes.delete(previousLast);
    }
    labelIndexes.add(lastIndex);
    for (const index of labelIndexes) {
      dom.trendChart.append(
        svgNode("text", {
          x: centerX(index),
          y: height - 6,
          "text-anchor": index === 0 ? "start" : index === daily.length - 1 ? "end" : "middle",
          fill: "#687671",
          "font-size": 9,
        }, formatMonthDay(daily[index].date)),
      );
    }
  }

  let resizeTimer = null;
  function handleResize() {
    window.clearTimeout(resizeTimer);
    resizeTimer = window.setTimeout(() => {
      if (state.usage) {
        renderChart(
          trendSeries(state.usage),
          state.usage.mode === "rolling",
        );
      }
    }, 120);
  }

  function handleVisibilityChange() {
    if (document.hidden) {
      stopLiveRefresh();
      if (isRollingPeriod() && state.controller) {
        state.controller.abort();
      }
      return;
    }
    if (isRollingPeriod()) {
      requestUsage({ auto: true });
    }
  }

  function bindEvents() {
    dom.periodButtons.addEventListener("click", (event) => {
      const button = event.target.closest("[data-period]");
      if (!button || button.dataset.period === state.period) {
        if (button?.dataset.period === "custom" && state.period === "custom") {
          dom.customForm.hidden = false;
        }
        return;
      }
      setPeriod(button.dataset.period);
    });

    dom.refreshButton.addEventListener("click", () => {
      refreshAll();
    });
    dom.initialRetry.addEventListener("click", () => {
      initializeDashboard();
    });
    dom.inlineRetry.addEventListener("click", () => {
      refreshAll();
    });

    dom.customStart.addEventListener("change", () => {
      if (dom.customEnd.value && dom.customStart.value > dom.customEnd.value) {
        dom.customEnd.value = dom.customStart.value;
      }
      updateCustomInputBounds();
      setFieldError(dom.customError, "");
    });
    dom.customEnd.addEventListener("change", () => {
      if (dom.customStart.value && dom.customEnd.value < dom.customStart.value) {
        dom.customStart.value = dom.customEnd.value;
      }
      updateCustomInputBounds();
      setFieldError(dom.customError, "");
    });

    dom.customForm.addEventListener("submit", (event) => {
      event.preventDefault();
      const start = dom.customStart.value;
      const end = dom.customEnd.value;
      const error = validateCustomDates(start, end);
      if (error) {
        setFieldError(dom.customError, error);
        return;
      }
      setFieldError(dom.customError, "");
      state.customStart = start;
      state.customEnd = end;
      requestUsage({ initial: !state.usage });
    });

    dom.rateForm.addEventListener("submit", (event) => {
      event.preventDefault();
      const normalized = dom.rateInput.value.trim().replace(",", ".");
      const rate = Number(normalized);
      if (!validRate(rate)) {
        dom.rateInput.setAttribute("aria-invalid", "true");
        setFieldError(dom.rateError, "请输入 0.0001 到 1000 之间的汇率。");
        return;
      }
      dom.rateInput.setAttribute("aria-invalid", "false");
      setFieldError(dom.rateError, "");
      state.manualRate = rate;
      storeRateOverride(rate);
      renderRateMetadata({
        usd_to_cny: rate,
        rate_source: "request",
        rate_state: "explicit",
      });
      requestUsage({ notify: true });
    });

    dom.rateReset.addEventListener("click", () => {
      if (state.manualRate === null) {
        return;
      }
      state.manualRate = null;
      clearStoredRateOverride();
      dom.rateReset.hidden = true;
      dom.rateApply.textContent = "应用覆盖";
      requestUsage({ notify: true });
    });

    dom.rateInput.addEventListener("input", () => {
      dom.rateInput.setAttribute("aria-invalid", "false");
      setFieldError(dom.rateError, "");
    });

    dom.modelSortSwitch.addEventListener("click", (event) => {
      const button = event.target.closest("[data-model-sort]");
      if (button) {
        setModelSort(button.dataset.modelSort);
      }
    });

    window.addEventListener("resize", handleResize, { passive: true });
    document.addEventListener("visibilitychange", handleVisibilityChange);
    window.addEventListener("pagehide", stopLiveRefresh, { once: true });
  }

  function start() {
    state.today = getShanghaiToday();
    state.customStart = addDays(state.today, -6);
    state.customEnd = state.today;
    state.manualRate = readStoredRateOverride();
    if (state.manualRate !== null) {
      dom.rateInput.value = String(state.manualRate);
      renderRateMetadata({
        usd_to_cny: state.manualRate,
        rate_source: "request",
        rate_state: "explicit",
      });
    }
    dom.customStart.value = state.customStart;
    dom.customEnd.value = state.customEnd;
    updateCustomInputBounds();
    bindEvents();
    initializeDashboard();
  }

  start();
})();
