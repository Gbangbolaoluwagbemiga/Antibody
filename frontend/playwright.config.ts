import { defineConfig, devices } from "@playwright/test";

/**
 * End-to-end tests of the real app against the live Unichain Sepolia deployment.
 *
 *   pnpm e2e                         # read-only checks: every page, every number against chain
 *   E2E_PRIVATE_KEY=0x… pnpm e2e     # plus the wallet journeys, signed and broadcast for real
 *
 * The wallet key needs a little Unichain Sepolia ETH. tUSDC and the demo tokens mint freely.
 */
const PORT = 5174;

export default defineConfig({
  testDir: "./e2e",
  testMatch: /.*\.spec\.ts/,
  timeout: 240_000,
  expect: { timeout: 45_000 },
  fullyParallel: false,
  workers: 1,
  retries: 0,
  reporter: [["list"]],
  use: {
    baseURL: `http://localhost:${PORT}`,
    ...devices["Desktop Chrome"],
    viewport: { width: 1440, height: 900 },
    trace: "retain-on-failure",
  },
  webServer: {
    command: `pnpm exec vite --port ${PORT} --strictPort`,
    url: `http://localhost:${PORT}`,
    reuseExistingServer: true,
    timeout: 60_000,
  },
});
