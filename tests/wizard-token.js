#!/usr/bin/env node
// SPDX-License-Identifier: LicenseRef-MITNC-1.0
'use strict';
/*
 * tests/wizard-token.js —— wizard.js 的两类前端回归（离线，node 即可）
 *
 * 1) AUDIT-FIX2-R2-11：linecheck 轮询的 token。旧实现里 setInterval 每轮都能
 *    发新的 loadLc，慢响应的旧 Promise 在超时或下一轮启动后仍会调用 lcDone，
 *    清掉新 timer、解除新任务的 busy 并重绘旧结果。这里用可控的假 timer /
 *    假 Promise 真跑 lcRun/lcPoll/lcDone（不是 node --check）。
 * 2) AUDIT-FIX2-R3-1：净机（mwan3 表未建）gate.can_wire=false 不得锁死第 0 步；
 *    已初始化的机器仍要拦，且 canProceed 与 doctorFailed 语义不能混。
 *
 * 做法：从 wizard.js 里按函数名抽出**真实实现**再 eval，不复制测试专用版本。
 * 用法：node tests/wizard-token.js [wizard.js]
 */
const fs = require('fs');
const path = require('path');
const vm = require('vm');

const FILE = process.argv[2] ||
	path.join(__dirname, '..', 'luci-app-isp-split',
		'htdocs', 'luci-static', 'resources', 'view', 'isp-split', 'wizard.js');
const src = fs.readFileSync(FILE, 'utf8');

/* 从 start（指向 '{'）开始做括号配对；跳过单/双引号字符串、行注释、块注释。 */
function matchBrace(s, start) {
	let depth = 0;
	let i = start;
	let q = '';
	while (i < s.length) {
		const c = s[i];
		if (q) {
			if (c === '\\') { i += 2; continue; }
			if (c === q) q = '';
			i++;
			continue;
		}
		if (c === '/' && s[i + 1] === '/') { const n = s.indexOf('\n', i); i = n < 0 ? s.length : n + 1; continue; }
		if (c === '/' && s[i + 1] === '*') { const n = s.indexOf('*/', i + 2); i = n < 0 ? s.length : n + 2; continue; }
		if (c === '"' || c === "'") { q = c; i++; continue; }
		if (c === '{') { depth++; i++; continue; }
		if (c === '}') {
			depth--;
			if (depth === 0) return i + 1;
			i++;
			continue;
		}
		i++;
	}
	throw new Error('unbalanced braces');
}

/* 抽顶层 `function name(...)` 或对象方法 `name: function(...)` 的完整源码。 */
function sliceFn(name) {
	const re = new RegExp('(?:^|\\n)(?:function\\s+' + name + '\\s*\\(|\\t' + name + ':\\s*function\\s*\\()');
	const m = re.exec(src);
	if (!m) throw new Error('function not found: ' + name);
	const open = src.indexOf('{', m.index + m[0].length - 1);
	return src.slice(m.index, matchBrace(src, open));
}

const parts = {};
for (const n of ['lcDone', 'lcNewToken', 'lcPoll', 'lcRun']) {
	try {
		parts[n] = sliceFn(n);
	} catch (e) {
		/* 旧版没有 lcNewToken：给一个等价的最小实现，好让断言落到 token 行为本身。 */
		if (n === 'lcNewToken')
			parts[n] = 'function lcNewToken(view) { view._lcToken = (+view._lcToken || 0) + 1; return view._lcToken; }';
		else
			throw e;
	}
}
for (const n of ['doctorFailed', 'isInitialized', 'gateBlocked', 'gateReasons', 'canProceed'])
	parts[n] = sliceFn(n);

let pass = 0, fail = 0;
const ok = (m) => { pass++; console.log('  \x1b[32m✓\x1b[0m ' + m); };
const ng = (m) => { fail++; console.log('  \x1b[31m✗\x1b[0m ' + m); };

/* ---------------- 1) R2-11 token ---------------- */
const timers = new Map();
let nextTimer = 1;
let now = 1000;
let tickCount = 0, paintCount = 0;
const lcDeferred = [];
const notes = [];

const ctx = {
	console,
	Math,
	Date: Object.assign(function () { return new Date(now); }, { now: () => now }),
	setTimeout, clearTimeout,
	window: {
		setInterval(fn) { const id = nextTimer++; timers.set(id, { fn, cleared: false }); return id; },
		clearInterval(id) { const t = timers.get(id); if (t) t.cleared = true; }
	},
	document: { body: { contains: () => true } },
	_ : (s) => s,
	E : () => ({ appendChild() {} }),
	ui: { addNotification() {} },
	LC_POLL_MS: 2500,
	LC_POLL_MAX_MS: 90000,
	parseJsonStr: (s) => { try { return JSON.parse(s); } catch (e) { return null; } },
	loadLc: () => new Promise((res, rej) => lcDeferred.push({ res, rej })),
};
vm.createContext(ctx);
for (const n of ['lcDone', 'lcNewToken', 'lcPoll', 'lcRun'])
	vm.runInContext(parts[n], ctx);

const view = {
	busy: false, _lcToken: 0, _lcTimer: null, _lcBtn: null, body: {},
	lc: null,
	lcTimerId: 0,
	setNote(s) { notes.push(s); },
	setOut(s, r, cls) { this._out = { s, r, cls }; },
	paintStep() { paintCount++; },
	runWizard() { this._rw = { res: null, rej: null }; const self = this; return new Promise((res, rej) => { self._rw.res = res; self._rw.rej = rej; }); }
};
const btn = { disabled: false };

/* 启动第一次体检；runWizard 的 Promise 由测试手动 resolve。 */
vm.runInContext('lcRun', ctx).call(null, view, btn);
const first = view._rw;
const firstToken = view._lcToken;
if (view.busy === true && firstToken === 1 && btn.disabled === true)
	ok('R2-11 lcRun 领到 token=1 并进入 busy');
else
	ng('R2-11 lcRun 未进入 busy/token（busy=' + view.busy + ' token=' + view._lcToken + '）');

/* 第一轮返回"后台探测中" -> 起 interval */
first.res({ code: 0, stdout: JSON.stringify({ started: true, running: true, pid: 42 }) });
Promise.resolve().then(() => {
	const timer1 = view._lcTimer;
	if (!timer1 || timers.get(timer1).cleared) {
		ng('R2-11 后台探测没有留下轮询 timer');
		return finish();
	}
	ok('R2-11 后台探测启动轮询 timer');

	/* tick 1：发一个慢 loadLc */
	timers.get(timer1).fn();
	const slow = lcDeferred.shift();
	if (slow) ok('R2-11 轮询发出 loadLc'); else ng('R2-11 轮询没有发 loadLc');

	/* 超时：tick 2 必须 lcDone（清 timer、busy=false、恢复按钮） */
	now += 91000;
	timers.get(timer1).fn();
	if (timers.get(timer1).cleared && view.busy === false && btn.disabled === false &&
		view._out && /90 秒/.test(view._out.s))
		ok('R2-11 超时出口复位 busy/按钮并清 timer');
	else
		ng('R2-11 超时出口未复位（cleared=' + timers.get(timer1).cleared +
			' busy=' + view.busy + ' btn=' + btn.disabled + '）');

	/* 用户在超时后重试：新 token + 新 timer */
	const paintBefore = paintCount;
	vm.runInContext('lcRun', ctx).call(null, view, btn);
	const second = view._rw;
	const secondToken = view._lcToken;
	second.res({ code: 0, stdout: JSON.stringify({ started: true, running: true, pid: 43 }) });
	Promise.resolve().then(() => {
		const timer2 = view._lcTimer;
		if (secondToken === firstToken + 1 && timer2 && timer2 !== timer1 && !timers.get(timer2).cleared)
			ok('R2-11 重试领到新 token 与新 timer');
		else
			ng('R2-11 重试没有新 token/timer（token=' + view._lcToken + ' timer=' + view._lcTimer + '）');

		/* 旧的慢响应此刻才回来：绝不能碰新 timer / 新 busy / 重绘 */
		slow.res({ generated: 999 });
		Promise.resolve().then(() => {
			if (!timers.get(timer2).cleared && view.busy === true && btn.disabled === true &&
				paintCount === paintBefore)
				ok('R2-11 旧 Promise 回调被 token 拦下（不清新 timer、不解除新 busy、不重绘）');
			else
				ng('R2-11 旧 Promise 改写了新任务（cleared=' + timers.get(timer2).cleared +
					' busy=' + view.busy + ' paint=' + (paintCount - paintBefore) + '）');

			/* 页面卸载：body 不在文档里 -> lcDone 清 timer */
			ctx.document.body.contains = () => false;
			timers.get(timer2).fn();
			if (timers.get(timer2).cleared && view.busy === false)
				ok('R2-11 页面卸载出口清 timer 并复位 busy');
			else
				ng('R2-11 卸载出口未复位（cleared=' + timers.get(timer2).cleared + '）');
			checkGate();
		});
	});
});

/* ---------------- 2) R3-1 净机 gate ---------------- */
function makeView(doctor) {
	const v = { state: { step: 0 }, doctor };
	for (const n of ['doctorFailed', 'isInitialized', 'gateBlocked', 'gateReasons', 'canProceed'])
		v[n] = vm.runInContext('({' + parts[n] + '})', ctx)[n];
	return v;
}

function checkGate() {
	const net = makeView({
		checks: [{ status: 'warn' }],
		host: { mwan3: { installed: true, nft: true, table: false } },
		gate: { can_wire: false, reasons: ['MWAN3_TABLE_MISSING'] },
	});
	if (net.gateBlocked() === false && net.canProceed() === true)
		ok('R3-1 净机（表未建）gate 不拦第 0 步，可进 bootstrap');
	else
		ng('R3-1 净机被 gate 锁死（blocked=' + net.gateBlocked() + ' proceed=' + net.canProceed() + '）');

	const ready = makeView({
		checks: [{ status: 'ok' }],
		host: { mwan3: { installed: true, nft: true, table: true } },
		gate: { can_wire: false, reasons: ['NO_POLICY'] },
	});
	if (ready.gateBlocked() === true && ready.canProceed() === false)
		ok('R3-1 已初始化机器仍被 gate 拦住');
	else
		ng('R3-1 已初始化机器的 gate 失效（blocked=' + ready.gateBlocked() + '）');

	const failed = makeView({
		checks: [{ status: 'fail' }],
		host: { mwan3: { installed: true, nft: true, table: true } },
		gate: { can_wire: true, reasons: [] },
	});
	if (failed.gateBlocked() === false && failed.canProceed() === false)
		ok('R3-1 fail 与 gate 分离：fail 仍拦，且不冒充 gate 原因');
	else
		ng('R3-1 fail/gate 语义混淆（blocked=' + failed.gateBlocked() + ' proceed=' + failed.canProceed() + '）');

	finish();
}

function finish() {
	console.log('通过 ' + pass + ' 项，失败 ' + fail + ' 项');
	process.exit(fail === 0 ? 0 : 1);
}
