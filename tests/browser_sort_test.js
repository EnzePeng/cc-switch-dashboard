const fs = require("fs");
const path = require("path");
const { chromium } = require("playwright-core");

const CLI_URL = process.argv.slice(2).find((argument) => argument.startsWith("http://") || argument.startsWith("https://"));
const BASE_URL = CLI_URL || process.env.CCS_TEST_URL || "http://127.0.0.1:8787";
const OUTPUT_DIR = path.resolve(__dirname, "..", "verification");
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

async function loadThirtyDays(page) {
  const responsePromise = page.waitForResponse(
    (response) => response.url().includes("/api/usage?") && response.status() === 200,
    { timeout: 10000 },
  );
  await page.locator('[data-period="30d"]').click();
  const response = await responsePromise;
  await page.waitForFunction(
    () => document.querySelector("#range-heading")?.textContent === "最近 30 天",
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

async function exerciseSorting(page, label) {
  const usage = await loadThirtyDays(page);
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
    const mobilePage = await mobileContext.newPage();
    problems.push(...watchPage(mobilePage, "mobile"));
    await mobilePage.goto(BASE_URL, { waitUntil: "domcontentloaded" });
    await waitForDashboard(mobilePage);
    await exerciseSorting(mobilePage, "mobile");
    await assertNoHorizontalOverflow(mobilePage, "mobile 390");
    await assertSortTouchTargets(mobilePage, "mobile 390");
    await mobilePage.locator("h1").scrollIntoViewIfNeeded();
    await mobilePage.screenshot({
      path: path.join(OUTPUT_DIR, "model-sort-mobile.png"),
      fullPage: true,
    });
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
    await exerciseSorting(desktopPage, "desktop");
    await assertNoHorizontalOverflow(desktopPage, "desktop 1440");
    await assertSortTouchTargets(desktopPage, "desktop 1440");
    await desktopPage.locator("h1").scrollIntoViewIfNeeded();
    await desktopPage.screenshot({
      path: path.join(OUTPUT_DIR, "model-sort-desktop.png"),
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
    }
    await desktopContext.close();

    assert(problems.length === 0, problems.join("\n"));
    console.log("PASS: aggregated cache hit rate and cache-read display");
    console.log("PASS: amount default sort, token sort, ranking, share, and progress");
    console.log("PASS: mobile and desktop layouts, touch targets, console, and network");
    console.log("PASS: screenshots verification/model-sort-mobile.png and verification/model-sort-desktop.png");
  } finally {
    await browser.close();
  }
})().catch((error) => {
  console.error(error.stack || error.message);
  process.exitCode = 1;
});
