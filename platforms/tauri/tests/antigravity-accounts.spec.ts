import {test, expect, type Page} from '@playwright/test';
import {mockDesktop} from './mock';
import {largeDesktop} from './fixtures/largeDesktop';

const visible = (page: Page) => page.locator('.preview-page:not([hidden])');
async function menu(page: Page, name: string) {
 await page.getByRole('button', {name: '更多', exact: true}).click();
 await page.getByRole('menuitem', {name, exact: true}).click();
}

test('adds a second Antigravity Google account via browser OAuth and displays both side by side without double-counting device history', async ({page}) => {
 const data = largeDesktop();
 const primary = data.accounts.find(a => a.family === 'antigravity')!;
 primary.enabled = true;
 primary.added = true;
 primary.email = 'first-google@gmail.com';
 primary.plan = 'Pro';
 primary.historyScope = 'device';
 const today = new Date().toISOString().slice(0, 10);
 primary.history = [{date: today, tokens: 240_000, cost: 1.5, models: [{model: 'gemini-3.1-pro', tokens: 240_000, cost: 1.5, variants: []}]}];

 await page.addInitScript(() => { (window as any).__panelFrame = {platform: 'macos', rounded: true}; });
 await mockDesktop(page, 'zh-Hans', false, data);
 await page.goto('/');

 // Single-account services stay clean on Home without repeating the email address.
 await expect(page.locator('.dashboard section[data-provider="antigravity"]')).not.toContainText('first-google@gmail.com');

 await menu(page, '订阅管理');
 await page.getByRole('button', {name: '添加账号', exact: true}).click();
 await visible(page).getByRole('button', {name: 'Antigravity', exact: true}).click();

 await expect(visible(page)).not.toContainText('已添加的账号都在订阅管理中');
 await visible(page).getByRole('textbox', {name: '账号备注（可选）', exact: true}).fill('备用订阅号');
 await visible(page).getByRole('button', {name: '浏览器登录 Google 账号', exact: true}).click();
 await expect(visible(page)).toContainText('请在浏览器中选择 Google 账号并完成授权。');
 await expect(visible(page).getByRole('button', {name: '复制链接', exact: true})).toBeVisible();

 const secondAccount = {
  ...structuredClone(primary),
  id: 'antigravity@second01',
  email: 'second-google@gmail.com',
  plan: 'Ultra',
  note: '备用订阅号',
  removable: true,
  metrics: primary.metrics.map(m => ({...m, id: m.id.replace('antigravity.', 'antigravity@second01.'), percent: m.percent != null ? 15 : null}))
 };
 await page.evaluate(account => {
  (window as any).__oauthNextPoll = {status: 'completed', account};
 }, secondAccount);

 await expect(page.getByRole('heading', {level: 1})).toHaveText('订阅管理');
 await expect(visible(page).getByRole('status')).toContainText('Antigravity · second-google@gmail.com');

 await page.getByRole('button', {name: '返回', exact: true}).click();
 const agGroup = page.locator('.dashboard section[data-provider="antigravity"]');
 await expect(agGroup).toHaveAttribute('data-multiple', 'true');
 await expect(agGroup).toContainText('first-google@gmail.com');
 await expect(agGroup).toContainText('second-google@gmail.com');

 // Device-scoped conversation history is counted once even when two Antigravity accounts are enabled.
 await menu(page, '用量统计');
 await expect(visible(page)).toContainText('240,000 tokens');
 await expect(visible(page)).not.toContainText('480,000 tokens');
});
