#!/usr/bin/env node
// SPDX-License-Identifier: LicenseRef-MITNC-1.0
'use strict';
/*
 * tests/wizard-token.js —— wizard.js 的前端回归（离线，node 即可）
 *
 * 3 步向导（0.7.0 起）：环境检查 → 认领你的宽带 → 一键启用。
 *  1) normalizeState：步号越界收敛到 [0, STEPS.length-1]；半截写入（done=1 但
 *     没有 done_at）按未完成处理，刷新后不会误显示“已完成”。
 *  2) gate.can_wire=false 只拦已初始化的机器（R3-1）：净机（mwan3 表未建）
 *     仍可进第 1 步；fail 项与 gate 分离，两者都不冒充对方原因。
 *  3) runWizard：不在 WIZ 白名单的键直接拒绝（code 126），白名单键拼 extra 参数。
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

/* 抽顶层 var 声明（STEPS / WIZ / STATE_SCHEMA 等）。 */
function sliceVar(name) {
	const re = new RegExp('^var ' + name + '\\s*=', 'm');
	const m = re.exec(src);
	if (!m) throw new Error('var not found: ' + name);
	let i = m.index + m[0].length;
	let depth = 0, q = '';
	const start = i;
	while (i < src.length) {
		const c = src[i];
		if (q) {
			if (c === '\\') { i += 2; continue; }
			if (c === q) q = '';
			i++;
			continue;
		}
		if (c === '"' || c === "'") { q = c; i++; continue; }
		if (c === '{' || c === '[' || c === '(') depth++;
		if (c === '}' || c === ']' || c === ')') depth--;
		if (c === ';' && depth === 0) break;
		i++;
	}
	return 'var ' + name + ' = ' + src.slice(start, i) + ';';
}

let pass = 0, fail = 0;
const ok = (m) => { pass++; console.log('  \x1b[32m✓\x1b[0m ' + m); };
const ng = (m) => { fail++; console.log('  \x1b[31m✗\x1b[0m ' + m); };

const ctx = {
	console, Math, Date,
	parseJsonStr: (s) => { try { return JSON.parse(s); } catch (e) { return null; } },
	_: (s) => s,
	CMD: '/usr/sbin/isp-split',
};
vm.createContext(ctx);
/* 注意：sliceVar 返回的是 `var X = ...;`，在 vm 里跑完直接挂在 context 上 */
for (const v of ['STEPS', 'WIZ', 'STATE_SCHEMA'])
	ctx[v] = vm.runInContext('(' + sliceVar(v).replace(/^var \w+ = /, '').replace(/;$/, '') + ')', ctx);
ctx.normalizeState = vm.runInContext('(' + sliceFn('normalizeState') + ')', ctx);
ctx.runWizard = vm.runInContext('({' + sliceFn('runWizard') + '})', ctx).runWizard;

/* ---------------- 1) normalizeState ---------------- */
const st = [
	ctx.normalizeState({ step: 5 }),
	ctx.normalizeState({ step: -1 }),
	ctx.normalizeState({ done: 1, done_at: 0, step: 1 }),
	ctx.normalizeState({ done: 1, done_at: 1234, step: 2 })
];
if (st[0].step === 0 && st[1].step === 0 && st[0].done === 0)
	ok('normalizeState：越界步号收敛回第 0 步（范围 0..' + (ctx.STEPS.length - 1) + '）');
else
	ng('normalizeState 步号收敛失效（step=' + st[0].step + ' / ' + st[1].step + '）');
if (st[2].done === 0 && st[3].done === 1 && st[3].done_at === 1234)
	ok('normalizeState：done=1 但没有 done_at 按未完成降级');
else
	ng('normalizeState 半截写入未降级（done=' + st[2].done + ' / ' + st[3].done + '）');

/* ---------------- 2) gate / canProceed ---------------- */
function makeView(doctor, step) {
	const v = { state: { step: step || 0 }, doctor };
	for (const n of ['doctorFailed', 'isInitialized', 'gateBlocked', 'canProceed'])
		v[n] = vm.runInContext('({' + sliceFn(n) + '})', ctx)[n];
	return v;
}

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

if (failed.canProceed() === false && makeView({ checks: [{ status: 'fail' }] }, 1).canProceed() === true)
	ok('canProceed 只在第 0 步做硬门（后续步骤不被 doctor 卡死）');
else
	ng('canProceed 的硬门范围不对');

/* ---------------- 3) runWizard 白名单 ---------------- */
const calls = [];
ctx.fs = {
	exec: (cmd, args) => { calls.push({ cmd, args }); return Promise.resolve({ code: 0 }); },
};
const rw = { runWizard: ctx.runWizard };

const denied = ctx.runWizard.call(rw, 'uninstall');
if (denied && typeof denied.then === 'function') {
	denied.then((r) => {
		if (r && r.code === 126 && calls.length === 0)
			ok('runWizard：非白名单键被拒绝（code 126，未执行任何命令）');
		else
			ng('runWizard 白名单失效（code=' + (r && r.code) + ' calls=' + calls.length + '）');

		return ctx.runWizard.call(rw, 'init', ['--bind', 'wan_only=wan1']).then(() => {
			if (calls.length === 1 && calls[0].cmd === ctx.CMD &&
				calls[0].args.join(' ') === 'init --bind wan_only=wan1')
				ok('runWizard：白名单键 + extra 参数被拼进同一 argv');
			else
				ng('runWizard extra 参数拼接异常（' + JSON.stringify(calls[0] && calls[0].args) + '）');
			finish();
		});
	});
} else {
	ng('runWizard 未返回 Promise');
	finish();
}

function finish() {
	console.log('通过 ' + pass + ' 项，失败 ' + fail + ' 项');
	process.exit(fail === 0 ? 0 : 1);
}
