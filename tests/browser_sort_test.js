const fs = require("fs");
const path = require("path");
const { chromium } = require("playwright-core");

const CLI_URL = process.argv.slice(2).find((argument) => argument.startsWith("http://") || argument.startsWith("https://"));
const BASE_URL = CLI_URL || process.env.CCS_TEST_URL || "http://127.0.0.1:8787";
const SCREENSHOT_ARGUMENT = process.argv.slice(2).find((argument) => argument.startsWith("--screenshots="));
const OUTPUT_DIR = path.resolve(
  SCREENSHOT_ARGUMENT
    ? SCREENSHOT_ARGUMENT.slice("--screenshots=".length)
    : process.env.CCS_SCREENSHOT_DIR || path.join(__dirname, "..", "verification"),
);
const CHROME_CANDIDATES = [
  process.env.CHROME_PATH,
  "C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe",
  "C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe",
].filter(Boolean);

function assert(condition, message) {
  if (!condition) {
    throw new Error(message);
  }
}

function browserExecutable() {
  const executable = CHROME_CANDIDATES.find((candidate) => fs.existsSync(candidate));
  if (!executable) {
    throw new Error("Chrome or Edge was not found. Set CHROME_PATH to a Chromium executable.");
  }
  return executable;
}

function fixed(value, digits) {
  if (digits === 0) {
    return Number(value).toFixed(0);
  }
  return Number(value).toFixed(digits).replace(/\.?0+$/, "");
}

function formatPercent(value) {
  if (value === null || value === undefined || !Number.isFinite(Number(value))) {
    return "—";
  }
  const percent = Number(value) * 100;
  if (percent > 0 && percent < 0.1) {
    return "<0.1%";
  }
  return `${fixed(percent, 1)}%`;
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

function watchPage(page, label) {
  const problems = [];
  page.on("console", (message) => {
    if (message.type() === "error" || message.type() === "warning") {
      problems.push(`${label} console ${message.type()}: ${message.text()}`);
    }
  });
  page.on("pageerror", (error) => {
    problems.push(`${label} pageerror: ${error.message}`);
  });
  page.on("requestfailed", (request) => {
    if (request.failure()?.errorText !== "net::ERR_ABORTED") {
      problems.push(
        `${label} requestfailed: ${request.method()} ${request.url()} ${request.failure()?.errorText}`,
      );
    }
  });
  page.on("response", (response) => {
    if (response.status() >= 400) {
      problems.push(`${label} HTTP ${response.status()}: ${response.url()}`);
    }
  });
  page.on("request", (request) => {
    if (!request.url().startsWith(`${BASE_URL}/`)) {
      problems.push(`${label} external request: ${request.url()}`);
    }
  });
  return problems;
}

async function waitForDashboard(page) {
  await page.locator("#dashboard-content").waitFor({ state: "visible", timeout: 10000 });
  await page.waitForFunction(() => {
    const count = document.querySelector("#model-count")?.textContent || "";
    return count !== "—" && count !== "暂无";
  });
}

function usageUrl(request) {
  if (!request.url().includes("/api/usage?")) {
    return null;
  }
  return new URL(request.url());
}

async function assertRateSourceVisible(page, label) {
  const source = await page.locator("#rate-source").getAttribute("data-source");
  assert(
    source === "cc-switch" || source === "fallback",
    `${label} rate source metadata is missing: ${source}`,
  );
  assert(
    !(await page.locator("#rate-source").textContent()).includes("正在读取"),
    `${label} rate source is still loading`,
  );
}

async function exerciseExplicitRateOverride(page, label) {
  const overrideResponse = page.waitForResponse(
    (response) => {
      if (!response.url().includes("/api/usage?") || response.status() !== 200) {
        return false;
      }
      return new URL(response.url()).searchParams.get("rate") === "7.35";
    },
    { timeout: 10000 },
  );
  await page.locator("#rate-input").fill("7.35");
  await page.locator("#rate-apply").click();
  const overridden = await (await overrideResponse).json();
  await waitForUsageIdle(page);
  assert(overridden.conversion.usd_to_cny === 7.35, `${label} override rate mismatch`);
  assert(overridden.conversion.rate_source === "request", `${label} override source mismatch`);
  assert(
    (await page.locator("#rate-source").textContent()).trim() === "手动覆盖",
    `${label} override badge mismatch`,
  );
  assert(await page.locator("#rate-reset").isVisible(), `${label} reset control is hidden`);

  const defaultResponse = page.waitForResponse(
    (response) => {
      if (!response.url().includes("/api/usage?") || response.status() !== 200) {
        return false;
      }
      return !new URL(response.url()).searchParams.has("rate");
    },
    { timeout: 10000 },
  );
  await page.locator("#rate-reset").click();
  const resetUsage = await (await defaultResponse).json();
  await waitForUsageIdle(page);
  assert(
    resetUsage.conversion.rate_source === "cc-switch" ||
      resetUsage.conversion.rate_source === "fallback",
    `${label} reset did not return to server rate metadata`,
  );
  assert(
    await page.locator("#rate-reset").isHidden(),
    `${label} reset control remained visible`,
  );
}

async function loadPeriod(page, period, heading) {
  const responsePromise = page.waitForResponse(
    (response) => response.url().includes("/api/usage?") && response.status() === 200,
    { timeout: 10000 },
  );
  await page.locator(`[data-period="${period}"]`).click();
  const response = await responsePromise;
  await page.waitForFunction(
    (expectedHeading) => document.querySelector("#range-heading")?.textContent === expectedHeading,
    heading,
  );
  return response.json();
}

async function readRows(page) {
  return page.locator(".model-row").evaluateAll((rows) => rows.map((row) => ({
    model: row.dataset.model,
    rank: row.querySelector(".model-rank")?.textContent || "",
    share: Number(row.dataset.share),
    shareText: row.querySelector(".model-share")?.textContent || "",
    requests: row.querySelector(".model-requests")?.textContent || "",
    tokens: row.querySelector(".model-tokens")?.textContent || "",
    cacheRate: row.querySelector(".model-cache-rate")?.textContent || "",
    cacheRead: row.querySelector(".model-cache-read")?.textContent || "",
    progress: row.querySelector(".model-share-track span")?.style.getPropertyValue("--share") || "",
  })));
}

async function assertRows(page, usage, metric, label) {
  const expected = metric === "tokens"
    ? sortModels(usage.by_model, "tokens")
    : usage.by_model;
  const rows = await readRows(page);
  assert(rows.length === expected.length, `${label} model count mismatch`);
  if (expected.length === 0) {
    return;
  }
  assert(
    JSON.stringify(rows.map((row) => row.model)) === JSON.stringify(expected.map((model) => model.model)),
    `${label} model order mismatch`,
  );

  const modelByName = new Map(expected.map((model) => [model.model, model]));
  for (const row of rows) {
    const model = modelByName.get(row.model);
    assert(model, `${label} unexpected model ${row.model}`);
    const expectedShare = metric === "tokens"
      ? (Number(usage.totals.total_tokens) > 0
        ? Number(model.total_tokens) / Number(usage.totals.total_tokens)
        : 0)
      : Number(model.share);
    assert(
      Math.abs(row.share - expectedShare) < 0.000001,
      `${label} ${row.model} share mismatch: ${row.share} vs ${expectedShare}`,
    );
    assert(
      row.shareText.includes(metric === "tokens" ? "Token占比" : "金额占比"),
      `${label} ${row.model} share label does not match ${metric}`,
    );
    assert(row.requests.includes("次请求"), `${label} ${row.model} is missing request count`);
    assert(row.tokens.includes("Token"), `${label} ${row.model} is missing total tokens`);
    assert(
      row.cacheRate === `缓存命中 ${formatPercent(model.cache_hit_rate)}`,
      `${label} ${row.model} cache hit rate mismatch`,
    );
    assert(
      row.cacheRead.startsWith("读取 ") && row.cacheRead.includes("Token"),
      `${label} ${row.model} is missing cache read amount`,
    );
    assert(
      Math.abs(Number.parseFloat(row.progress) - expectedShare * 100) < 0.01,
      `${label} ${row.model} progress mismatch`,
    );
  }

  assert(rows[0].rank === "01", `${label} first rank is not 01`);
}

async function assertNoHorizontalOverflow(page, label) {
  const dimensions = await page.evaluate(() => ({
    scrollWidth: document.documentElement.scrollWidth,
    clientWidth: document.documentElement.clientWidth,
    bodyScrollWidth: document.body.scrollWidth,
  }));
  assert(
    dimensions.scrollWidth <= dimensions.clientWidth &&
      dimensions.bodyScrollWidth <= dimensions.clientWidth,
    `${label} has horizontal overflow: ${JSON.stringify(dimensions)}`,
  );
}

async function assertSortTouchTargets(page, label) {
  for (const button of await page.locator(".model-sort-button").all()) {
    const box = await button.boundingBox();
    assert(box && box.height >= 43.5, `${label} sort button height is ${box?.height}`);
  }
}

async function assertPeriodControls(page, label, options = {}) {
  const minimumWidth = options.minimumWidth ?? 43.5;
  const controls = await page.locator(".period-button").evaluateAll((buttons) =>
    buttons
      .filter((button) => button.offsetParent !== null)
      .map((button) => {
        const rect = button.getBoundingClientRect();
        return {
          text: button.textContent.trim(),
          width: rect.width,
          height: rect.height,
          clientWidth: button.clientWidth,
          scrollWidth: button.scrollWidth,
        };
      }),
  );
  assert(controls.length === 7, `${label} should expose all seven period controls`);
  for (const control of controls) {
    assert(control.height >= 43.5, `${label} period ${control.text} height is ${control.height}`);
    assert(
      control.width >= minimumWidth,
      `${label} period ${control.text} width is ${control.width}`,
    );
    assert(
      control.scrollWidth <= control.clientWidth + 1,
      `${label} period ${control.text} text is clipped`,
    );
  }
  const periodWidth = await page.locator("#period-buttons").evaluate((element) => ({
    clientWidth: element.clientWidth,
    scrollWidth: element.scrollWidth,
  }));
  assert(
    periodWidth.scrollWidth <= periodWidth.clientWidth + 1,
    `${label} period control requires horizontal scrolling`,
  );
}

async function exerciseSorting(page, label) {
  const usage = await loadPeriod(page, "30d", "最近 30 天");
  assert(
    (await page.locator('[data-model-sort="cost"]').getAttribute("aria-pressed")) === "true",
    `${label} amount sort is not the default`,
  );
  assert(
    (await page.locator("#model-sort-label").textContent()).trim() === "按金额降序",
    `${label} default sort label is wrong`,
  );
  await assertRows(page, usage, "cost", `${label} amount`);

  let usageRequests = 0;
  const countUsageRequest = (request) => {
    if (request.url().includes("/api/usage?")) {
      usageRequests += 1;
    }
  };
  page.on("request", countUsageRequest);
  await page.locator('[data-model-sort="tokens"]').click();
  await page.waitForTimeout(180);
  page.off("request", countUsageRequest);
  assert(usageRequests === 0, `${label} token sorting should not refetch usage`);
  assert(
    (await page.locator('[data-model-sort="tokens"]').getAttribute("aria-pressed")) === "true",
    `${label} token sort button is not active`,
  );
  assert(
    (await page.locator("#model-sort-label").textContent()).trim() === "按总 Token 降序",
    `${label} token sort label is wrong`,
  );
  await assertRows(page, usage, "tokens", `${label} token`);

  await page.locator('[data-model-sort="cost"]').click();
  await assertRows(page, usage, "cost", `${label} restored amount`);
  await page.locator('[data-model-sort="tokens"]').click();
  await assertRows(page, usage, "tokens", `${label} token screenshot state`);
  return usage;
}

function assertRollingMetadata(usage, windowKey) {
  const expectedBuckets = windowKey === "5m" ? 10 : 12;
  const expectedBucketSeconds = windowKey === "5m" ? 30 : 300;
  const expectedRefreshSeconds = windowKey === "5m" ? 30 : 60;
  assert(usage.mode === "rolling", `${windowKey} API mode is not rolling`);
  assert(usage.range.window === windowKey, `${windowKey} range window mismatch`);
  assert(usage.range.bucket_count === expectedBuckets, `${windowKey} bucket metadata mismatch`);
  assert(usage.range.bucket_seconds === expectedBucketSeconds, `${windowKey} bucket size mismatch`);
  assert(
    usage.range.auto_refresh_seconds === expectedRefreshSeconds,
    `${windowKey} auto refresh metadata mismatch`,
  );
  assert(usage.trend.buckets.length === expectedBuckets, `${windowKey} trend bucket count mismatch`);
  assert(
    usage.trend.buckets.every((bucket) => "cache_hit_rate" in bucket),
    `${windowKey} buckets are missing cache hit rate`,
  );
}

async function assertRollingUi(page, usage, windowKey, label) {
  const includeSeconds = windowKey === "5m";
  const expectedHeading = windowKey === "5m" ? "最近 5 分钟" : "最近 1 小时";
  const expectedRefresh = windowKey === "5m" ? "每 30 秒自动刷新" : "每 60 秒自动刷新";
  const rangeText = (await page.locator("#range-dates").textContent()).trim();
  const freshness = (await page.locator("#freshness-text").textContent()).trim();
  const boundary = (await page.locator("#boundary-text").textContent()).trim();
  assert(
    (await page.locator(`[data-period="${windowKey}"]`).getAttribute("aria-pressed")) === "true",
    `${label} ${windowKey} period is not active`,
  );
  assert(
    await page.locator(".period-button[aria-pressed=true]").count() === 1,
    `${label} ${windowKey} has multiple active period controls`,
  );
  assert(
    (await page.locator("#range-heading").textContent()).trim() === expectedHeading,
    `${label} ${windowKey} heading mismatch`,
  );
  assert(
    (await page.locator("#trend-heading").textContent()).trim() === "分钟级趋势",
    `${label} ${windowKey} trend heading mismatch`,
  );
  assert(
    (await page.locator("#daily-list .daily-row").count()) === usage.trend.bucket_count,
    `${label} ${windowKey} trend rows mismatch`,
  );
  assert(freshness.includes(expectedRefresh), `${label} ${windowKey} auto refresh label missing`);
  assert(boundary.includes("开始包含，结束不含"), `${label} ${windowKey} boundary semantics missing`);
  if (includeSeconds) {
    assert(/\d{2}:\d{2}:\d{2}/.test(rangeText), `${label} 5m range is missing seconds`);
    assert(/\d{2}:\d{2}:\d{2}/.test(freshness), `${label} 5m freshness is missing seconds`);
  } else {
    assert(!/\d{2}:\d{2}:\d{2}/.test(rangeText), `${label} 1h range should not show seconds`);
    assert(!/\d{2}:\d{2}:\d{2}/.test(freshness), `${label} 1h freshness should not show seconds`);
  }
}

async function exerciseLiveSorting(page, usage, label) {
  await page.locator('[data-model-sort="cost"]').click();
  assert(
    (await page.locator('[data-model-sort="cost"]').getAttribute("aria-pressed")) === "true",
    `${label} live amount sort is not active`,
  );
  await assertRows(page, usage, "cost", `${label} live amount`);
  await page.locator('[data-model-sort="tokens"]').click();
  assert(
    (await page.locator('[data-model-sort="tokens"]').getAttribute("aria-pressed")) === "true",
    `${label} live token sort is not active`,
  );
  await assertRows(page, usage, "tokens", `${label} live token`);
}

function waitForWindowUsage(page) {
  return page.waitForResponse(
    (response) => response.url().includes("/api/usage?") &&
      response.url().includes("window=") &&
      response.status() === 200,
    { timeout: 10000 },
  );
}

async function waitForUsageIdle(page) {
  await page.waitForFunction(
    () => document.querySelector("#refresh-button")?.getAttribute("aria-busy") === "false",
  );
}

async function setDocumentVisibility(page, hidden) {
  await page.evaluate((isHidden) => {
    Object.defineProperty(document, "hidden", {
      configurable: true,
      get: () => isHidden,
    });
    Object.defineProperty(document, "visibilityState", {
      configurable: true,
      get: () => (isHidden ? "hidden" : "visible"),
    });
    document.dispatchEvent(new Event("visibilitychange"));
  }, hidden);
}

(async () => {
  fs.mkdirSync(OUTPUT_DIR, { recursive: true });
  const browser = await chromium.launch({
    executablePath: browserExecutable(),
    headless: true,
    args: ["--force-device-scale-factor=1"],
  });
  const problems = [];

  try {
    const mobileContext = await browser.newContext({
      viewport: { width: 390, height: 844 },
      deviceScaleFactor: 1,
      isMobile: true,
      hasTouch: true,
      locale: "zh-CN",
      timezoneId: "Asia/Shanghai",
    });
    await mobileContext.addInitScript(() => {
      window.localStorage.setItem("cc-switch-dashboard-usd-cny-rate", "7.2");
      window.localStorage.removeItem("cc-switch-dashboard-manual-rate-override-v1");
    });
    const mobilePage = await mobileContext.newPage();
    const mobileUsageUrls = [];
    mobilePage.on("request", (request) => {
      const url = usageUrl(request);
      if (url) {
        mobileUsageUrls.push(url);
      }
    });
    problems.push(...watchPage(mobilePage, "mobile"));
    await mobilePage.goto(BASE_URL, { waitUntil: "domcontentloaded" });
    await waitForDashboard(mobilePage);
    assert(mobileUsageUrls.length > 0, "mobile initial usage request was not observed");
    assert(
      !mobileUsageUrls[0].searchParams.has("rate"),
      "legacy persisted rate was sent on the default request",
    );
    await assertRateSourceVisible(mobilePage, "mobile initial");
    assert(
      (await mobilePage.locator('[data-period="today"]').getAttribute("aria-pressed")) === "true",
      "Today is not the default period",
    );
    assert(
      (await mobilePage.locator("#range-heading").textContent()).trim() === "今天",
      "Default range heading is not Today",
    );
    await assertPeriodControls(mobilePage, "mobile 390");
    await exerciseSorting(mobilePage, "mobile");
    await assertNoHorizontalOverflow(mobilePage, "mobile 390");
    await assertSortTouchTargets(mobilePage, "mobile 390");

    const fiveMinuteUsage = await loadPeriod(mobilePage, "5m", "最近 5 分钟");
    assertRollingMetadata(fiveMinuteUsage, "5m");
    await assertRollingUi(mobilePage, fiveMinuteUsage, "5m", "mobile");
    await exerciseLiveSorting(mobilePage, fiveMinuteUsage, "mobile 5m");
    await assertNoHorizontalOverflow(mobilePage, "mobile 5m");
    await mobilePage.locator("h1").scrollIntoViewIfNeeded();
    await mobilePage.mouse.move(1, 1);
    await mobilePage.screenshot({
      path: path.join(OUTPUT_DIR, "rolling-5m-mobile.png"),
      fullPage: true,
    });

    const oneHourUsage = await loadPeriod(mobilePage, "1h", "最近 1 小时");
    assertRollingMetadata(oneHourUsage, "1h");
    await assertRollingUi(mobilePage, oneHourUsage, "1h", "mobile");
    await exerciseLiveSorting(mobilePage, oneHourUsage, "mobile 1h");
    await assertNoHorizontalOverflow(mobilePage, "mobile 1h");
    await mobileContext.close();

    const desktopContext = await browser.newContext({
      viewport: { width: 1440, height: 1000 },
      deviceScaleFactor: 1,
      locale: "zh-CN",
      timezoneId: "Asia/Shanghai",
    });
    const desktopPage = await desktopContext.newPage();
    problems.push(...watchPage(desktopPage, "desktop"));
    await desktopPage.goto(BASE_URL, { waitUntil: "domcontentloaded" });
    await waitForDashboard(desktopPage);
    await assertRateSourceVisible(desktopPage, "desktop initial");
    await exerciseExplicitRateOverride(desktopPage, "desktop");
    await exerciseSorting(desktopPage, "desktop");
    const desktopOneHourUsage = await loadPeriod(desktopPage, "1h", "最近 1 小时");
    assertRollingMetadata(desktopOneHourUsage, "1h");
    await assertRollingUi(desktopPage, desktopOneHourUsage, "1h", "desktop");
    await exerciseLiveSorting(desktopPage, desktopOneHourUsage, "desktop 1h");
    await assertNoHorizontalOverflow(desktopPage, "desktop 1440");
    await assertSortTouchTargets(desktopPage, "desktop 1440");
    await assertPeriodControls(desktopPage, "desktop 1440");
    await desktopPage.locator("h1").scrollIntoViewIfNeeded();
    await desktopPage.mouse.move(1, 1);
    await desktopPage.screenshot({
      path: path.join(OUTPUT_DIR, "rolling-1h-desktop.png"),
      fullPage: true,
    });

    for (const viewport of [
      { width: 320, height: 720 },
      { width: 390, height: 844 },
      { width: 768, height: 900 },
      { width: 1440, height: 1000 },
    ]) {
      await desktopPage.setViewportSize(viewport);
      await desktopPage.waitForTimeout(160);
      await assertNoHorizontalOverflow(desktopPage, `${viewport.width}px viewport`);
      await assertPeriodControls(desktopPage, `${viewport.width}px viewport`, {
        minimumWidth: viewport.width < 360 ? 0 : 43.5,
      });
    }
    await desktopContext.close();

    const timerContext = await browser.newContext({
      viewport: { width: 390, height: 844 },
      deviceScaleFactor: 1,
      isMobile: true,
      hasTouch: true,
      locale: "zh-CN",
      timezoneId: "Asia/Shanghai",
    });
    const timerPage = await timerContext.newPage();
    await timerPage.clock.install();
    problems.push(...watchPage(timerPage, "timer"));
    await timerPage.goto(BASE_URL, { waitUntil: "domcontentloaded" });
    await waitForDashboard(timerPage);

    let windowRequests = 0;
    timerPage.on("request", (request) => {
      if (request.url().includes("window=")) {
        windowRequests += 1;
      }
    });

    const fiveMinuteResponse = waitForWindowUsage(timerPage);
    await timerPage.locator('[data-period="5m"]').click();
    await fiveMinuteResponse;
    await waitForUsageIdle(timerPage);
    assert(windowRequests === 1, "5m initial request count mismatch");

    await timerPage.clock.fastForward(29000);
    assert(windowRequests === 1, "5m auto-refresh fired early");
    const fiveMinuteAutoResponse = waitForWindowUsage(timerPage);
    await timerPage.clock.fastForward(1000);
    await fiveMinuteAutoResponse;
    await waitForUsageIdle(timerPage);
    assert(windowRequests === 2, "5m auto-refresh did not fire at 30 seconds");

    const oneHourResponse = waitForWindowUsage(timerPage);
    await timerPage.locator('[data-period="1h"]').click();
    await oneHourResponse;
    await waitForUsageIdle(timerPage);
    const afterSwitchCount = windowRequests;
    await timerPage.clock.fastForward(59000);
    assert(windowRequests === afterSwitchCount, "1h timer was not reset when switching periods");
    const oneHourAutoResponse = waitForWindowUsage(timerPage);
    await timerPage.clock.fastForward(1000);
    await oneHourAutoResponse;
    await waitForUsageIdle(timerPage);
    assert(
      windowRequests === afterSwitchCount + 1,
      "1h auto-refresh did not fire at 60 seconds",
    );

    const beforeHideCount = windowRequests;
    await setDocumentVisibility(timerPage, true);
    await timerPage.clock.fastForward(120000);
    assert(windowRequests === beforeHideCount, "auto-refresh continued while hidden");
    const visibleResponse = waitForWindowUsage(timerPage);
    await setDocumentVisibility(timerPage, false);
    await visibleResponse;
    await waitForUsageIdle(timerPage);
    assert(windowRequests === beforeHideCount + 1, "visible tab did not refresh immediately");

    const manualResponse = waitForWindowUsage(timerPage);
    await timerPage.locator("#refresh-button").click();
    await manualResponse;
    await waitForUsageIdle(timerPage);
    const afterManualCount = windowRequests;

    const todayResponse = timerPage.waitForResponse(
      (response) => response.url().includes("/api/usage?") &&
        response.url().includes("start=") &&
        response.status() === 200,
    );
    await timerPage.locator('[data-period="today"]').click();
    await todayResponse;
    await waitForUsageIdle(timerPage);
    await timerPage.clock.fastForward(180000);
    assert(windowRequests === afterManualCount, "calendar period did not cancel live refresh");
    await timerContext.close();

    assert(problems.length === 0, problems.join("\n"));
    console.log("PASS: 5-minute and 1-hour rolling API metadata and trend buckets");
    console.log("PASS: legacy persisted rate ignored, CC Switch source shown, and explicit override reset");
    console.log("PASS: live-window sorting, cache rates, cache reads, and responsive layout");
    console.log("PASS: 30-second and 60-second timers, reset, hidden pause, and visible refresh");
    console.log(`PASS: screenshots ${path.join(OUTPUT_DIR, "rolling-5m-mobile.png")} and ${path.join(OUTPUT_DIR, "rolling-1h-desktop.png")}`);
  } finally {
    await browser.close();
  }
})().catch((error) => {
  console.error(error.stack || error.message);
  process.exitCode = 1;
});
