#!/bin/sh
# SPDX-License-Identifier: LicenseRef-MITNC-1.0
# tests/audit-fix.sh —— 三轮审计修复的回归断言（离线，不需要路由器）
#
# 覆盖：
#   A1/R2-1..3 操作锁与体检锁：元数据发布失败、回收者竞态、可验证所有权
#   A2/R2-4..6 cron 重写：只删自己的任务、服务操作分别检查、IFS 恢复
#   A3        日变化闸门不依赖校验源在线
#   A4/R1-1   真实 rollback 入口：缺 .stamp / apply 失败 / 正常回滚
#   A5/C10    doctor 位段与算术注入（含 R2-A5a 十进制前导零）
#   A6/R2-9   32 位总量熔断：上限前 / 恰好上限 / 上限后 + 单集合边界
#   R1-2/R3-3 私有 UCI 事务：临时包名 + 私有 confdir，不读全局 delta
#   C9/R2-10/R3-2/R3-6 awk 兼容、引号内所有权文本、Tab/CRLF、三解释器真跑
#   C12/R2-12 配置解析：行尾注释、合法拼接拒绝改写
#   C13/R2-13 失败日期与计数同一权威记录（失败/成功/再失败/中断重试）
#   R3-5      无 libm awk：CGNAT/私网判定不用 2^k
#   R4        selftest/export 持锁、批文件写入检查、export 先验路径
#   R2-11/R3-1 wizard.js：轮询 token 竞态、净机 gate（node 子测试）
#   R5-1/R5-2  净机新装：init --bind / bootstrap 不因 delete 不存在项失败
#   R5-3       bootstrap --rollback 走私有事务，不捎带提交管理员 delta
#
# 做法：从真实脚本里**按函数名抽出实现**再 eval，不复制一份"测试专用实现"——
# 复制会让测试和产品代码各走各的（本仓库 F7 的教训）。rollback 与 UCI 事务
# 走真实脚本/真实函数 + 最小 nft/uci 替身，断言看实际磁盘状态，不看注释。
# 用法：sh tests/audit-fix.sh
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC=$ROOT/files/usr/sbin/isp-split
DOC=$ROOT/files/usr/lib/isp-split/doctor.sh
LIB=$ROOT/files/usr/lib/isp-split
TMP=$(mktemp -d 2>/dev/null) ||
	TMP=$(mktemp -d /tmp/isp-split-audit.XXXXXX 2>/dev/null) ||
	{ echo "无法创建临时目录" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT

pass=0
fail=0
ok() { pass=$((pass + 1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
ng() { fail=$((fail + 1)); printf '  \033[31m✗\033[0m %s\n' "$1"; }

# 抽顶层函数（定义以 `name() {` 开头、以第 0 列的 `}` 收尾；兼容单行函数）
extract() { # <file> <func>
	awk -v f="$2" '
		index($0, f "() {") == 1 {
			p = 1
			print
			if ($0 ~ /\}[[:space:]]*$/) exit
			next
		}
		p { print }
		p && $0 == "}" { exit }
	' "$1"
}

# 抽缩进一层的函数（主脚本里有些函数定义在 _cmd_fetch_body 内部）
extract_nested() { # <file> <func>
	awk -v f="$2" '
		index($0, f "() {") > 0 && $0 ~ /^[\t ]/ { p = 1; ind = $0; sub(/[^\t ].*$/, "", ind) }
		p { print }
		p && $0 == ind "}" { exit }
	' "$1"
}

# 抽一段区间：从匹配 <start> 的行开始，到匹配 <end> 的行之前结束（end 行不含）
extract_region() { # <file> <start-fixed> <end-fixed>
	awk -v s="$2" -v e="$3" '
		index($0, s) > 0 { p = 1 }
		p && index($0, e) > 0 { exit }
		p { print }
	' "$1"
}

log() { :; }
die() { echo "die: $*" >&2; exit 9; }

echo "== A1/R2-1..3 操作锁：元数据发布 / 回收竞态 / 体检锁所有权"
A1=$TMP/a1
mkdir -p "$A1/state"
STATE_DIR=$A1/state
OP_LOCK=$STATE_DIR/op.lock
OP_LOCK_OWNER=0
OP_LOCK_DEPTH=0
eval "$(extract "$SRC" _lock_publish)"
eval "$(extract "$SRC" _lock_reclaim_begin)"
eval "$(extract "$SRC" _lock_reclaim_end)"
eval "$(extract "$SRC" _op_lock_age)"
eval "$(extract "$SRC" _op_lock_try)"
eval "$(extract "$SRC" _op_lock_release)"
eval "$(extract "$SRC" _op_lock_cleanup)"

# A1-1：元数据为空的旧锁（mkdir 后写 pid/started 前崩溃）必须能回收。
# 旧实现在这里无条件 return 1，于是每次等待都超时、重启也不自愈。
rm -rf "$OP_LOCK" "$OP_LOCK.reclaim"
mkdir -p "$OP_LOCK"
touch -t 202001010000 "$OP_LOCK"
OP_LOCK_OWNER=0
_op_lock_try
_rc=$?
if [ "$_rc" -eq 0 ] && [ "$OP_LOCK_OWNER" = "1" ]; then
	ok "A1-1 空元数据陈旧锁被回收（不再永久死锁）"
else
	ng "A1-1 空元数据陈旧锁未被回收（rc=$_rc）"
fi
_op_lock_release

# A1-2：刚建的（宽限期内）空锁仍按"在跑"处理，不许抢。
rm -rf "$OP_LOCK" "$OP_LOCK.reclaim"
mkdir -p "$OP_LOCK"
OP_LOCK_OWNER=0
_op_lock_try
_rc=$?
if [ "$_rc" -eq 1 ]; then
	ok "A1-2 宽限期内的空锁按在跑处理（不抢 mkdir->写元数据窗口）"
else
	ng "A1-2 刚建的空锁被抢（rc=$_rc）"
fi

# A1-3：pid 还在但已超过 6 小时 -> 允许回收（防 pid 复用永久锁死）
rm -rf "$OP_LOCK" "$OP_LOCK.reclaim"
mkdir -p "$OP_LOCK"
printf '%s\n' "$$" >"$OP_LOCK/pid"
printf '%s\n' 1000000000 >"$OP_LOCK/started"
touch -t 202001010000 "$OP_LOCK"
OP_LOCK_OWNER=0
_op_lock_try
_rc=$?
if [ "$_rc" -eq 0 ]; then
	ok "A1-3 超过 6 小时的活 pid 锁被回收"
else
	ng "A1-3 超过 6 小时的活 pid 锁未回收（rc=$_rc）"
fi
_op_lock_release

# A1-4：活 pid + 新时间戳 -> 认定在跑
rm -rf "$OP_LOCK" "$OP_LOCK.reclaim"
mkdir -p "$OP_LOCK"
printf '%s\n' "$$" >"$OP_LOCK/pid"
date +%s >"$OP_LOCK/started"
OP_LOCK_OWNER=0
_op_lock_try
_rc=$?
if [ "$_rc" -eq 1 ] && [ "$OP_LOCK_PID" = "$$" ]; then
	ok "A1-4 活 pid 的新锁按在跑处理并回报持有者 pid"
else
	ng "A1-4 活 pid 的新锁被误抢（rc=$_rc pid=${OP_LOCK_PID:-?}）"
fi

# A1-5：已有活着的回收者在处理 -> 本轮让出（R2-2：按 pid 判活，而不是按 mtime）
rm -rf "$OP_LOCK" "$OP_LOCK.reclaim"
mkdir -p "$OP_LOCK"
printf '%s\n' 1000000000 >"$OP_LOCK/started"
touch -t 202001010000 "$OP_LOCK"
sleep 60 &
_sleep_pid=$!
mkdir -p "$OP_LOCK.reclaim"
printf '%s\n' "$_sleep_pid" >"$OP_LOCK.reclaim/pid"
date +%s >"$OP_LOCK.reclaim/started"
touch -d '100 seconds ago' "$OP_LOCK.reclaim" 2>/dev/null || touch -t 202001010000 "$OP_LOCK.reclaim"
OP_LOCK_OWNER=0
_op_lock_try
_rc=$?
if [ "$_rc" -eq 1 ]; then
	ok "A1-5 活着的回收者被暂停>30s 也不会被抢（不会双持有者）"
else
	ng "A1-5 暂停的回收者被抢（rc=$_rc）"
fi
kill "$_sleep_pid" 2>/dev/null
wait "$_sleep_pid" 2>/dev/null

# A1-6：回收者崩掉（pid 已死）-> 用 rename 原子接管后仍能回收
rm -rf "$OP_LOCK" "$OP_LOCK.reclaim" "$OP_LOCK.reclaim.stale."*
mkdir -p "$OP_LOCK" "$OP_LOCK.reclaim"
printf '%s\n' 1000000000 >"$OP_LOCK/started"
printf '%s\n' 999999 >"$OP_LOCK.reclaim/pid"
touch -t 202001010000 "$OP_LOCK"
OP_LOCK_OWNER=0
_op_lock_try
_rc=$?
if [ "$_rc" -eq 0 ] && [ ! -d "$OP_LOCK.reclaim" ]; then
	ok "A1-6 崩溃回收者的标记被原子接管，回收通道不会永久堵死"
else
	ng "A1-6 遗留 .reclaim 堵死回收通道（rc=$_rc）"
fi

# A1-6b：_lock_reclaim_end 只删自己的标记（可验证所有权）
mkdir -p "$OP_LOCK.reclaim"
printf '%s\n' 999999 >"$OP_LOCK.reclaim/pid"
_lock_reclaim_end "$OP_LOCK"
if [ -d "$OP_LOCK.reclaim" ]; then
	ok "A1-6b 回收结束只删自己的标记（pid 不匹配时保留）"
else
	ng "A1-6b 回收结束删掉了别人的标记"
fi
rm -rf "$OP_LOCK" "$OP_LOCK.reclaim"

# A1-7：release 只删自己的锁
rm -rf "$OP_LOCK"
mkdir -p "$OP_LOCK"
printf '%s\n' 999999 >"$OP_LOCK/pid"
OP_LOCK_OWNER=1
OP_LOCK_DEPTH=1
_op_lock_release
if [ -d "$OP_LOCK" ]; then
	ok "A1-7 release 不删别人的锁（pid 不匹配时保留）"
else
	ng "A1-7 release 删掉了别人的锁"
fi
rm -rf "$OP_LOCK" "$OP_LOCK.reclaim"

# R2-1：元数据发布失败（date 写不出 epoch / 满盘 / 只读）不得进入临界区。
# 用 date 失败模拟 _lock_publish 的第一步失败；旧写法 || true 之后仍 OWNER=1。
rm -rf "$OP_LOCK" "$OP_LOCK.reclaim"
OP_LOCK_OWNER=0
date() { return 1; }
_op_lock_try
_rc=$?
unset -f date
if [ "$_rc" -eq 2 ] && [ "$OP_LOCK_OWNER" = "0" ] && [ ! -d "$OP_LOCK" ]; then
	ok "R2-1 元数据发布失败时返回 2 且不持锁（旧写法会 OWNER=1）"
else
	ng "R2-1 元数据发布失败仍持锁（rc=$_rc owner=$OP_LOCK_OWNER lock=$([ -d "$OP_LOCK" ] && echo 在 || echo 无)）"
fi

# A1-9：体检锁（_lc_lock_try）同一类缺陷：空元数据锁不得永久判定"在跑"
LC_LOCK=$STATE_DIR/linecheck.lock
eval "$(extract "$SRC" _lc_now)"
eval "$(extract "$SRC" _lc_lock_age)"
eval "$(extract "$SRC" _lc_lock_try)"
rm -rf "$LC_LOCK" "$LC_LOCK.reclaim"
mkdir -p "$LC_LOCK"
touch -t 202001010000 "$LC_LOCK"
LC_LOCK_OWNER=0
_lc_lock_try
_rc=$?
if [ "$_rc" -eq 0 ] && [ "$LC_LOCK_OWNER" = "1" ]; then
	ok "A1-9 体检锁的空元数据陈旧锁被回收（不再永久死锁）"
else
	ng "A1-9 体检锁空元数据仍未回收（rc=$_rc）"
fi
rm -rf "$LC_LOCK" "$LC_LOCK.reclaim"
mkdir -p "$LC_LOCK"
LC_LOCK_OWNER=0
_lc_lock_try
_rc=$?
[ "$_rc" -eq 1 ] && ok "A1-10 体检锁宽限期内仍按在跑处理" || ng "A1-10 体检锁刚建的空锁被抢（rc=$_rc）"
rm -rf "$LC_LOCK" "$LC_LOCK.reclaim"

# R2-3：体检锁的元数据发布失败也不得报成功（旧写法 || true 后 OWNER=1）
mkdir -p "$LC_LOCK"
rm -rf "$LC_LOCK"
LC_LOCK_OWNER=0
date() { return 1; }
_lc_lock_try
_rc=$?
unset -f date
if [ "$_rc" -eq 2 ] && [ "$LC_LOCK_OWNER" = "0" ] && [ ! -d "$LC_LOCK" ]; then
	ok "R2-3 体检锁元数据发布失败时返回 2 且不持锁"
else
	ng "R2-3 体检锁元数据失败仍报成功（rc=$_rc owner=$LC_LOCK_OWNER）"
fi

# A1-8：init 不许清掉 OP_LOCK 的 trap，INT/TERM 必须退出
if grep -q "trap '_init_cleanup' EXIT" "$SRC" &&
	grep -q "trap '_init_cleanup; exit 130' INT TERM" "$SRC" &&
	! grep -q 'trap - EXIT INT TERM' "$SRC" &&
	extract_nested "$SRC" _init_cleanup | grep -q '_op_lock_cleanup'; then
	ok "A1-8 init 的 trap 不再清除 OP_LOCK，且 INT/TERM 会退出"
else
	ng "A1-8 init 仍会清掉 OP_LOCK trap 或中断后继续执行"
fi

# R3-4：die() 不得提前解锁；EXIT trap 统一做业务清理再释放锁。
if extract "$SRC" die | grep -v '^[[:space:]]*#' | grep -q '_op_lock_cleanup'; then
	ng "R3-4 die() 仍在提前释放操作锁"
elif grep -q "trap '_op_lock_cleanup' EXIT" "$SRC"; then
	ok "R3-4 die() 不再提前解锁，锁由 EXIT trap 统一释放"
else
	ng "R3-4 缺少 EXIT 兜底解锁（die 后锁会泄漏）"
fi

echo "== A2/R2-4..6 cron 重写：只删自己的标记行 / 换行注入 / 字符集 / IFS"
A2=$TMP/a2
mkdir -p "$A2/crontabs"
CRONTAB=$A2/crontabs/root
eval "$(extract "$SRC" _tmp_next_to)"
eval "$(extract "$SRC" _cron_rewrite)"
eval "$(extract "$SRC" _cron_expr_ok)"

cat >"$CRONTAB" <<'EOF'
0 3 * * * /usr/sbin/isp-split plan >/dev/null   # 管理员自己的任务，提到 isp-split
30 2 * * * /usr/bin/backup.sh
0 4 * * * /usr/sbin/isp-split refresh >/dev/null 2>&1 # isp-split 数据备份
17 4 * * * /usr/sbin/isp-split refresh >/dev/null 2>&1 # isp-split
EOF
_cron_rewrite '5 5 * * * /usr/sbin/isp-split refresh >/dev/null 2>&1 # isp-split'
_rc=$?
if [ "$_rc" -eq 0 ] &&
	grep -q '管理员自己的任务' "$CRONTAB" &&
	grep -q '数据备份' "$CRONTAB" &&
	grep -q 'backup.sh' "$CRONTAB" &&
	grep -q '^5 5 \* \* \* ' "$CRONTAB" &&
	[ "$(grep -c 'isp-split refresh' "$CRONTAB")" = "2" ]; then
	ok "A2-1/R2-4 只替换本插件任务；尾注「# isp-split 数据备份」不再被误删"
else
	ng "A2-1/R2-4 cron 重写误删/未替换（rc=$_rc）"
	sed 's/^/    /' "$CRONTAB"
fi

_cron_expr_ok '17 4 * * *' && ok "A2-2 合法表达式 17 4 * * * 通过" || ng "A2-2 合法表达式被拒"
_cron_expr_ok '*/5 4 * * 1-5' && ok "A2-3 合法表达式 */5 4 * * 1-5 通过" || ng "A2-3 合法表达式被拒"
_cron_expr_ok '1.5 4 * * *' && ng "A2-4 '.' 仍被放行（字符类范围问题未修）" ||
	ok "A2-4 '1.5' 被拒（,-/ 不再当范围放行 '.'）"
_cron_expr_ok '17 4 * * *; reboot' && ng "A2-5 分号注入被放行" || ok "A2-5 分号注入被拒"
_cron_nl=$(printf '17 4 * * *\n* * * * * root id')
if _cron_expr_ok "$_cron_nl"; then
	ng "A2-6 含换行的表达式被放行（可注入额外 crontab 行）"
else
	ok "A2-6 含换行的表达式被拒"
fi
_cron_expr_ok '17 4 * *' && ng "A2-7 4 段表达式被放行" || ok "A2-7 段数不为 5 被拒"

# R2-6：IFS 原值为空（已设置但为空）必须恢复成空串，不能 unset 后重新启用分词。
if (IFS=
	_cron_expr_ok '17 4 * * *' && [ "${IFS+x}" = "x" ] && [ -z "$IFS" ]); then
	ok "R2-6 IFS 原值为空时恢复为空串（不 unset、不重新启用分词）"
else
	ng "R2-6 IFS 原值为空时被 unset"
fi
if (unset IFS
	_cron_expr_ok '17 4 * * *' && [ "${IFS+x}" != "x" ]); then
	ok "R2-6 IFS 原本未设置时仍保持 unset"
else
	ng "R2-6 IFS 原本未设置却被赋成空串"
fi

if [ "$(id -u)" = "0" ]; then
	echo "  - 读错误用例跳过（root 读得动 chmod 000 的文件）"
else
	_cr_before=$(md5sum "$CRONTAB" | awk '{ print $1 }')
	chmod 000 "$CRONTAB"
	_cron_rewrite '5 5 * * * /usr/sbin/isp-split refresh # isp-split'
	_rc=$?
	chmod 644 "$CRONTAB"
	_cr_after=$(md5sum "$CRONTAB" | awk '{ print $1 }')
	if [ "$_rc" -ne 0 ] && [ "$_cr_before" = "$_cr_after" ]; then
		ok "A2-8 读取失败时不覆盖 crontab（满盘/ENOSPC 不清空 root 任务）"
	else
		ng "A2-8 读取失败仍改写了 crontab（rc=$_rc）"
	fi
fi

# R2-5：两个服务操作分别检查、如实报告已完成步骤（结构断言，避免依赖 /etc）。
_i5=$(extract "$SRC" _cmd_install_body)
if printf '%s\n' "$_i5" | grep -q '_cr_restart=1' &&
	printf '%s\n' "$_i5" | grep -q '_cr_enable=1' &&
	! printf '%s\n' "$_i5" | grep -q 'cron restart >/dev/null 2>&1 || true' &&
	printf '%s\n' "$_i5" | grep -q 'return 1'; then
	ok "R2-5 restart/enable 分别检查并返回非 0（不再无条件报「已注册」）"
else
	ng "R2-5 服务操作仍吞失败或未报告已完成步骤"
fi

echo "== A3 日变化闸门不依赖校验源在线"
A3=$TMP/a3
mkdir -p "$A3/raw/clang" "$A3/new"
printf '1.0.0.0/24\n' >"$A3/raw/clang/chinatelecom.txt"
printf '1.0.0.0/26\n' >"$A3/new/chinatelecom.txt"
ISP_DIFF_MAX_DELTA_PCT=3
ISP_TABLE="chinatelecom:isp_tel:wan_only:1"
RAW_ARCHIVE=$A3/raw
_source_file_of() { printf '%s.txt' "$2"; }
_source_has_map() { return 1; }
_row_check_row() { return 0; }
eval "$(extract "$SRC" _delta_check)"
_delta_check clang "$A3/new" >/dev/null 2>&1
_rc=$?
if [ "$_rc" -eq 3 ]; then
	ok "A3-1 只有本地主源基线也能拒绝异常缩水（不要求校验源在线）"
else
	ng "A3-1 无校验源时跳过日变化检查（rc=$_rc，期望 3）"
fi
if grep -q '_verify_declared' "$SRC" &&
	! grep -q 'if \[ -n "\$_verify_ok" \] && \[ "\$_force" != "1" \]; then' "$SRC"; then
	ok "A3-2 闸门条件已解绑 \$_verify_ok"
else
	ng "A3-2 闸门条件仍绑定 \$_verify_ok"
fi

# R2-7：交叠/嵌套 CIDR 必须先去重求并集再数地址（旧写法 1.0.0.0/24 + /25 = 384）
mkdir -p "$A3/over/raw/clang" "$A3/over/new"
printf '1.0.0.0/24\n1.0.0.0/25\n' >"$A3/over/raw/clang/chinatelecom.txt"
printf '1.0.0.0/24\n' >"$A3/over/new/chinatelecom.txt"
RAW_ARCHIVE=$A3/over/raw
_delta_check clang "$A3/over/new" >"$A3/over.log" 2>&1
_rc=$?
if [ "$_rc" -eq 0 ] &&
	awk '/chinatelecom/ { exit !($2 == 256 && $3 == 256) }' "$A3/over.log"; then
	ok "R2-7 交叠 CIDR 先求并集（旧数据 /24+/25 仍算 256，变化率 0）"
else
	ng "R2-7 交叠 CIDR 被重复计数"
	sed 's/^/    /' "$A3/over.log"
fi

echo "== A4/C12/R2-8 配置写入：行尾注释 / 合法拼接 / 回滚不截断"
A4=$TMP/a4
CONF=$A4/isp-split.conf
mkdir -p "$A4"
cat >"$CONF" <<'EOF'
DNS_MODE="bind" # 行尾注释
DNS_TABLE="223.5.5.5"
OTHER_KEY=1
EOF
_conf_key_norm() { printf '%s' "$1"; }
_conf_validate() { return 0; }
eval "$(extract "$SRC" _conf_write)"
eval "$(extract "$SRC" _conf_val)"
_conf_write DNS_MODE "dnsmasq" >/dev/null 2>&1
_rc=$?
if [ "$_rc" -eq 0 ] &&
	[ "$(_conf_val DNS_MODE)" = "dnsmasq" ] &&
	grep -q '^OTHER_KEY=1' "$CONF" &&
	[ "$(_conf_val DNS_TABLE)" = "223.5.5.5" ]; then
	ok "C12 单行值带行尾 # 注释不再吞掉后续配置"
else
	ng "C12 配置解析吞行（rc=$_rc）"
	sed 's/^/    /' "$CONF"
fi

# R2-12：合法拼接 KEY="a""b" 读侧要能解析，写侧必须拒绝改写且保留后继键
CONF2=$A4/concat.conf
printf 'KEY="a""b"\nOTHER_KEY=1\n' >"$CONF2"
_cv=$(_conf_val KEY "$CONF2")
( _conf_write KEY "x" "$CONF2" ) >/dev/null 2>&1
_rc=$?
if [ "$_cv" = "ab" ] && [ "$_rc" -ne 0 ] &&
	grep -q '^OTHER_KEY=1' "$CONF2" && grep -q '^KEY="a""b"' "$CONF2"; then
	ok "R2-12 KEY=\"a\"\"b\" 读侧拼接为 ab；写侧拒绝改写且后继键不丢"
else
	ng "R2-12 拼接赋值处理错误（val=$_cv rc=$_rc）"
	sed 's/^/    /' "$CONF2"
fi
printf 'KEY=""\nOTHER_KEY=2\n' >"$CONF2"
( _conf_write KEY "y" "$CONF2" ) >/dev/null 2>&1
_rc=$?
if [ "$_rc" -eq 0 ] && [ "$(_conf_val KEY "$CONF2")" = "y" ] && grep -q '^OTHER_KEY=2' "$CONF2"; then
	ok "R2-12 KEY=\"\"（单个空串）仍可正常改写"
else
	ng "R2-12 单个空串被误判成拼接（rc=$_rc）"
fi
# R2-12 续行回归：多行值改写后必须继续处理后面的键（旧状态机在续行里丢 B）。
printf 'A="one\ntwo"\nB=2\n' >"$CONF2"
( _conf_write A "new" "$CONF2" ) >/dev/null 2>&1
_rc=$?
if [ "$_rc" -eq 0 ] && [ "$(_conf_val A "$CONF2")" = "new" ] &&
	[ "$(_conf_val B "$CONF2")" = "2" ]; then
	ok "R2-12 多行值改写后后继键 B 仍在（续行状态机跨行保留）"
else
	ng "R2-12 多行值改写吞掉了后继键（rc=$_rc B=[$(_conf_val B "$CONF2")]）"
	sed 's/^/    /' "$CONF2"
fi
printf "C='x\ny'\nD=4\n" >"$CONF2"
( _conf_write C "z" "$CONF2" ) >/dev/null 2>&1
if [ "$(_conf_val C "$CONF2")" = "z" ] && [ "$(_conf_val D "$CONF2")" = "4" ]; then
	ok "R2-12 单引号多行值同样不吞后继键"
else
	ng "R2-12 单引号多行值吞键（C=[$(_conf_val C "$CONF2")] D=[$(_conf_val D "$CONF2")]）"
fi

if awk '/mv -f "\$_tmp" "\$_target" \|\| \{/,/^\t}/' "$SRC" |
	awk '/cp -f "\$_backup"/{ cp = NR } /rm -f "\$_backup"/{ rm = NR } END { exit !(cp && rm && cp < rm) }'; then
	ok "A4-1 _conf_write 回滚先回写备份再清理（不再必败）"
else
	ng "A4-1 _conf_write 回滚仍是先 rm 备份再 cp"
fi
if grep -q 'cp -f "\$_backup" "\$_rb_tmp"' "$SRC" &&
	grep -q 'mv -f "\$_rb_tmp" "\$_target"' "$SRC" &&
	! grep -q 'cp -f "\$_backup" "\$_target"' "$SRC"; then
	ok "R2-8 回滚先写同目录临时文件再原子替换（cp 不再截断现用文件）"
else
	ng "R2-8 回滚仍直接 cp 到现用路径"
fi

# rollback 快照名不是时间戳 -> 必须拒绝（真实 body + 真实 log/return 语义）
A4B=$TMP/a4b
BASE=$A4B/base
WORK=$A4B/work
DATA=$BASE/data
mkdir -p "$BASE/.history/not-a-timestamp" "$DATA"
printf 'x\n' >"$BASE/.history/not-a-timestamp/isp_tel.txt"
eval "$(extract "$SRC" _cmd_rollback_body)"
( _cmd_rollback_body ) >/dev/null 2>&1
_rc=$?
if [ "$_rc" -ne 0 ] && [ -d "$DATA" ]; then
	ok "A4-3 快照目录名非时间戳时拒绝回滚（数据未动）"
else
	ng "A4-3 非时间戳快照被接受（rc=$_rc）"
fi

echo "== R1-1 真实 rollback 入口：缺 .stamp / apply 失败 / 正常回滚"
RB=$TMP/rb
mkdir -p "$RB/bin" "$RB/base/data" "$RB/base/work" "$RB/base/state" "$RB/etc" "$RB/base/.history/20240101-000000"
cat >"$RB/bin/nft" <<'NFT'
#!/bin/sh
echo "nft $*" >>"${NFT_LOG:-/dev/null}"
case "$1" in
list)
	case "$*" in
	*"table inet mwan3"*) exit 0 ;;
	*"chain inet mwan3 mwan3_output"*)
		printf 'table inet mwan3 {\n\tchain mwan3_output {\n\t\ttype filter hook output priority 0; policy accept;\n\t\tjump mwan3_rules\n\t}\n}\n'
		exit 0 ;;
	*) exit 0 ;;
	esac
	;;
-c) exit "${NFT_FAIL_C:-0}" ;;
-f)
	if [ -n "${NFT_BATCH_DIR:-}" ]; then
		mkdir -p "$NFT_BATCH_DIR"
		cp "$2" "$NFT_BATCH_DIR/$(date +%s%N).nft" 2>/dev/null || true
	fi
	exit "${NFT_FAIL_F:-0}"
	;;
esac
exit 0
NFT
cat >"$RB/bin/uci" <<'UCI'
#!/bin/sh
while [ $# -gt 0 ]; do
	case "$1" in
	-q) shift ;;
	-c|-t) shift 2 ;;
	*) break ;;
	esac
done
[ "$1" = "get" ] && exit 1
exit 0
UCI
chmod +x "$RB/bin/nft" "$RB/bin/uci"
printf 'ISP_TABLE="clang:isp_tel:wan_only:1"\nIP_SPLIT=""\nCOUNT_FALLBACK="0"\n' >"$RB/etc/conf"
printf '192.0.2.0/24\n' >"$RB/base/data/clang.txt"
date +%s >"$RB/base/data/.stamp"
printf 'clang\n' >"$RB/base/data/.sets"
printf '198.51.100.0/24\n' >"$RB/base/.history/20240101-000000/clang.txt"
printf 'clang\n' >"$RB/base/.history/20240101-000000/.sets"

_rb_run() { # <NFT_FAIL_F>
	env PATH="$RB/bin:$PATH" ISP_SPLIT_BASE="$RB/base" \
		ISP_SPLIT_CONF="$RB/etc/conf" ISP_SPLIT_MWAN3="$RB/etc/mwan3" \
		ISP_SPLIT_LIB="$LIB" NFT_LOG="$RB/nft.log" \
		NFT_BATCH_DIR="$RB/batches" NFT_FAIL_F="$1" \
		sh "$SRC" rollback >"$RB/out.log" 2>&1
}

# 1) 缺 .stamp 的快照：旧实现 nft 替身返回成功就把 DATA 换成快照。
rm -rf "$RB/base/work"/* "$RB/base/state"/* "$RB/nft.log" "$RB/batches"
if [ -e "$RB/base/.history/20240101-000000/.stamp" ]; then
	rm -f "$RB/base/.history/20240101-000000/.stamp"
fi
_rb_run 0
_rc=$?
if [ "$_rc" -ne 0 ] && [ "$(cat "$RB/base/data/clang.txt")" = "192.0.2.0/24" ] &&
	[ ! -e "$RB/base/data.old" ] && grep -q '缺少 .stamp' "$RB/out.log"; then
	ok "R1-1a 缺 .stamp 的快照被拒绝，rc≠0 且 DATA 未被替换"
else
	ng "R1-1a 缺 .stamp 仍替换了 DATA（rc=$_rc data=$(cat "$RB/base/data/clang.txt")）"
fi

# 2) 快照完整，但实弹 nft -f 失败：必须恢复原目录并重放原批（192.0.2.0/24）。
date +%s >"$RB/base/.history/20240101-000000/.stamp"
rm -rf "$RB/base/work"/* "$RB/base/state"/* "$RB/nft.log" "$RB/batches"
_rb_run 1
_rc=$?
_replay=$(cat "$RB"/batches/*.nft 2>/dev/null | tail -20)
_batches=$(ls -1 "$RB"/batches/*.nft 2>/dev/null | wc -l | tr -d ' ')
if [ "$_rc" -ne 0 ] && [ "$(cat "$RB/base/data/clang.txt")" = "192.0.2.0/24" ] &&
	[ "$_batches" -ge 2 ] && printf '%s' "$_replay" | grep -q '192.0.2.0/24'; then
	ok "R1-1b apply 失败时恢复原目录并重放原批（DATA 回到 192.0.2.0/24）"
else
	ng "R1-1b apply 失败未恢复/未重放（rc=$_rc batches=$_batches data=$(cat "$RB/base/data/clang.txt")）"
fi

# 3) 快照完整 + nft 成功：正常回滚到快照，并保留 .stamp/.sets。
rm -rf "$RB/base/work"/* "$RB/base/state"/* "$RB/nft.log" "$RB/batches"
_rb_run 0
_rc=$?
if [ "$_rc" -eq 0 ] && [ "$(cat "$RB/base/data/clang.txt")" = "198.51.100.0/24" ] &&
	[ -f "$RB/base/data/.stamp" ] && [ -f "$RB/base/data/.sets" ]; then
	ok "R1-1c 完整快照正常回滚（.stamp/.sets 一并保留）"
else
	ng "R1-1c 正常回滚失败（rc=$_rc data=$(cat "$RB/base/data/clang.txt")）"
	sed 's/^/    /' "$RB/out.log" | tail -8
fi

echo "== R1-2/R3-3 私有 UCI 事务：临时包名 + 私有 confdir，不读全局 delta"
U=$TMP/uci
mkdir -p "$U/bin" "$U/s/config" "$U/etc" "$U/work"
cat >"$U/bin/uci" <<'FAKEUCI'
#!/bin/sh
S=${FAKE_UCI_STATE:?}
CONFDIR=""
while [ $# -gt 0 ]; do
	case "$1" in
	-q) shift ;;
	-c) CONFDIR=$2; shift 2 ;;
	-t) shift 2 ;;
	*) break ;;
	esac
done
cmd=$1
shift
printf '%s|%s\n' "${CONFDIR:-GLOBAL}" "$cmd $*" >>"$S/calls.log"
cfgfile() {
	if [ -n "$CONFDIR" ]; then printf '%s/%s' "$CONFDIR" "$1"; else printf '%s/config/%s' "$S" "$1"; fi
}
showpkg() {
	_f=$(cfgfile "$1")
	[ -f "$_f" ] || return 1
	awk -v p="$1" '
		/^[ \t]*config[ \t]/ {
			sec = $3; gsub(/[\047"]/, "", sec); print p "." sec "=" $2; next
		}
		/^[ \t]*option[ \t]/ {
			opt = $2; v = $0
			sub(/^[ \t]*option[ \t]+[^ \t]+[ \t]+/, "", v)
			gsub(/^[\047"]/, "", v); gsub(/[\047"]$/, "", v)
			print p "." sec "." opt "=\047" v "\047"
		}
	' "$_f"
}
# 非隔离读路径叠加管理员的全局待提交改动（模拟 /tmp/.uci）。
delta_get() {
	[ -z "$CONFDIR" ] || return 1
	[ -f "$S/global_delta" ] || return 1
	awk -F= -v k="$1" '$1 == k { v = $0; sub(/^[^=]*=/, "", v); print v; got = 1 }
		END { exit !got }' "$S/global_delta"
}
case "$cmd" in
show)
	[ "${FAKE_UCI_FAIL_SHOW:-0}" = "1" ] && exit 1
	showpkg "$1" || exit 1
	if [ -z "$CONFDIR" ] && [ -f "$S/global_delta" ]; then
		awk -F= -v p="$1" 'index($0, p ".") == 1 {
			k = $0; sub(/=.*/, "", k); v = $0; sub(/^[^=]*=/, "", v)
			print k "=\047" v "\047"
		}' "$S/global_delta"
	fi
	;;
get)
	if delta_get "$1"; then exit 0; fi
	_pkg=${1%%.*}; _rest=${1#*.}
	showpkg "$_pkg" 2>/dev/null | awk -F= -v k="$_rest" '
		{ p = $1; sub(/^[^.]*\./, "", p); if (p == k) { v = $0; sub(/^[^=]*=/, "", v); print v; got = 1; exit } }
		END { exit !got }'
	;;
set)
	_left=${1%%=*}; _val=${1#*=}
	_pkg=${_left%%.*}; _rest=${_left#*.}; _sec=${_rest%%.*}; _opt=${_rest#*.}
	_f=$(cfgfile "$_pkg")
	[ -f "$_f" ] || exit 1
	awk -v sec="$_sec" -v opt="$_opt" -v val="$_val" '
		/^[ \t]*config[ \t]/ {
			if (inb && !done) { print "\toption " opt " \047" val "\047"; done = 1 }
			inb = 0
			n = split($0, q, "\047")
			if (n >= 2 && q[2] == sec) inb = 1
			print; next
		}
		inb && /^[ \t]*option[ \t]/ {
			split($0, f, /[ \t]+/)
			if (f[3] == opt) { print "\toption " opt " \047" val "\047"; done = 1; next }
		}
		{ print }
		END { if (inb && !done) print "\toption " opt " \047" val "\047" }
	' "$_f" >"$_f.new" && mv "$_f.new" "$_f" || exit 1
	;;
commit|revert) : ;;
*) exit 1 ;;
esac
FAKEUCI
chmod +x "$U/bin/uci"
cat >"$U/etc/mwan3" <<'EOF'
config interface 'wan1'
	option metric '7'

config interface 'wan2'
	option metric '9'
EOF
printf 'mwan3.wan1.metric=99\n' >"$U/s/global_delta"
CFG_MWAN3=$U/etc/mwan3
WORK=$U/work
cp "$U/etc/mwan3" "$U/s/config/mwan3"
eval "$(extract "$SRC" _uci_txn_run)"
eval "$(extract "$SRC" uci)"
eval "$(extract "$SRC" _uci_txn_begin)"
eval "$(extract "$SRC" _uci_txn_commit)"
eval "$(extract "$SRC" _uci_txn_unchanged)"
eval "$(extract "$SRC" _uci_txn_install)"
eval "$(extract "$SRC" _uci_txn_end)"
eval "$(extract "$SRC" _mwan3_atomic_install)"
PATH="$U/bin:$PATH"
export PATH
FAKE_UCI_STATE=$U/s
export FAKE_UCI_STATE
: >"$U/s/calls.log"

# 控制组：旧写法（只有 -t、包名仍叫 mwan3）会读到管理员的 99。
_UCI_TXN_DIR=""
_UCI_TXN_REAL=""
_UCI_TXN_PKG=""
_UCI_TXN_DELTA=""
_UCI_TXN_ORIG=""
_oldread=$(uci -q get mwan3.wan1.metric 2>/dev/null)
_uci_txn_begin mwan3 || ng "R1-2 无法建立私有事务"
if [ "$_oldread" = "99" ]; then
	ok "R1-2 替身忠实模拟全局 delta（旧 -t 形态会读到 99）"
else
	ng "R1-2 替身没有模拟全局 delta（读到 '$_oldread'）"
fi
_newread=$(uci -q get mwan3.wan1.metric 2>/dev/null)
case "$_UCI_TXN_PKG" in
*.* | '') _pkg_bad=1 ;;
*) _pkg_bad=0 ;;
esac
if [ "$_newread" = "'7'" ] && [ "$_pkg_bad" = "0" ] &&
	printf '%s' "$_UCI_TXN_PKG" | grep -q "^mwan3_txn_"; then
	ok "R1-2 事务内读不到全局 delta（读到 $_newread），包名 $_UCI_TXN_PKG 不含点"
else
	ng "R1-2 事务仍读入全局 delta（read=$_newread pkg=$_UCI_TXN_PKG）"
fi
uci set mwan3.wan1.metric=5 || ng "R1-2 事务内 set 失败"
if _uci_txn_commit && _uci_txn_install; then
	_inst=$(cat "$CFG_MWAN3")
	if printf '%s' "$_inst" | grep -q "option metric '5'" &&
		! printf '%s' "$_inst" | grep -q '99'; then
		ok "R1-2 commit 后原子替换：只落私有改动，管理员未提交的 99 未被带出"
	else
		ng "R1-2 提交内容错误"
		printf '%s\n' "$_inst" | sed 's/^/    /'
	fi
else
	ng "R1-2 commit/install 失败"
fi
if [ "$(grep -c '^GLOBAL|' "$U/s/calls.log")" = "1" ] &&
	[ "$(grep -c "|set mwan3_txn_" "$U/s/calls.log")" = "1" ] &&
	grep -q '^mwan3.wan1.metric=99$' "$U/s/global_delta"; then
	ok "R1-2 所有事务调用都带私有 confdir，全局 delta 未被改写"
else
	ng "R1-2 有调用绕过了私有 confdir"
	sed 's/^/    /' "$U/s/calls.log"
fi
_uci_txn_end

# 事务 commit 失败（show 解析失败）必须 return 非 0，调用方不得替换正式配置。
cp "$U/s/config/mwan3" "$U/etc/mwan3"
_before=$(md5sum "$CFG_MWAN3" | awk '{ print $1 }')
_uci_txn_begin mwan3
uci set mwan3.wan1.metric=6
FAKE_UCI_FAIL_SHOW=1
export FAKE_UCI_FAIL_SHOW
_uci_txn_commit
_rc=$?
unset FAKE_UCI_FAIL_SHOW
_uci_txn_end
_after=$(md5sum "$CFG_MWAN3" | awk '{ print $1 }')
if [ "$_rc" -ne 0 ] && [ "$_before" = "$_after" ]; then
	ok "R1-2 私有事务 commit/解析失败时返回非 0，正式配置未动"
else
	ng "R1-2 commit 失败仍报告成功（rc=$_rc）"
fi

echo "== R5-1/R5-2 净机新装：delete 不存在的 use_member/track_ip 不再当致命"
# 真实用户第一印象路径：配置里没有任何 mwan3 policy/interface（净机）。
# 旧写法对刚建段里"本来就不存在"的选项执行 uci delete，libuci 返回非 0
# 被当成致命错误，首次 init --bind / bootstrap --apply 直接失败（B8）。
# 这里用忠实的 uci 替身（delete 对不存在项返回 1、commit 会合并全局 delta）
# 跑真实函数，断言看落盘后的正式文件。
R5=$TMP/r5
mkdir -p "$R5/bin" "$R5/s/config" "$R5/etc" "$R5/work" "$R5/state"
cat >"$R5/bin/uci" <<'FAKEUCI'
#!/bin/sh
# 最小 uci 替身：支持 -q/-c/-t、show/get/set/delete/add_list/commit，
# delete 对不存在的选项/段返回 1（与 libuci 一致，R5 的根因就在这里），
# 非私有 confdir 的 commit 会把 global_delta 合并进正式配置（模拟管理员
# 在 /tmp/.uci 里的待提交改动），以便对照"全局 commit 会捎带 delta"。
S=${FAKE_UCI_STATE:?}
CONFDIR=""
while [ $# -gt 0 ]; do
	case "$1" in
	-q) shift ;;
	-c) CONFDIR=$2; shift 2 ;;
	-t) shift 2 ;;
	*) break ;;
	esac
done
cmd=$1
shift
printf '%s|%s\n' "${CONFDIR:-GLOBAL}" "$cmd $*" >>"$S/calls.log"
cfgfile() {
	if [ -n "$CONFDIR" ]; then
		printf '%s/%s' "$CONFDIR" "$1"
	else
		printf '%s/%s' "${FAKE_UCI_CONFDIR:-$S/config}" "$1"
	fi
}
showpkg() {
	_f=$(cfgfile "$1")
	[ -f "$_f" ] || return 1
	awk -v p="$1" '
		/^[ \t]*config[ \t]/ {
			sec = $3; gsub(/[\047"]/, "", sec); print p "." sec "=" $2; next
		}
		/^[ \t]*(option|list)[ \t]/ {
			opt = $2; v = $0
			sub(/^[ \t]*(option|list)[ \t]+[^ \t]+[ \t]+/, "", v)
			gsub(/^[\047"]/, "", v); gsub(/[\047"]$/, "", v)
			print p "." sec "." opt "=\047" v "\047"
		}
	' "$_f"
}
delta_get() {
	[ -z "$CONFDIR" ] || return 1
	[ -f "$S/global_delta" ] || return 1
	_v=$(awk -F= -v k="$1" '$1 == k { v = $0; sub(/^[^=]*=/, "", v); print v; got = 1 }
		END { exit !got }' "$S/global_delta")
	[ -n "$_v" ] || return 1
	printf '%s\n' "$_v"
}
case "$cmd" in
show)
	showpkg "$1" || exit 1
	if [ -z "$CONFDIR" ] && [ -f "$S/global_delta" ]; then
		awk -F= -v p="$1" 'index($0, p ".") == 1 {
			k = $0; sub(/=.*/, "", k); v = $0; sub(/^[^=]*=/, "", v)
			print k "=\047" v "\047"
		}' "$S/global_delta"
	fi
	;;
get)
	if _dv=$(delta_get "$1"); then printf '%s\n' "$_dv"; exit 0; fi
	_pkg=${1%%.*}; _rest=${1#*.}
	showpkg "$_pkg" 2>/dev/null | awk -F= -v k="$_rest" '
		{ p = $1; sub(/^[^.]*\./, "", p);
		  if (p == k) { v = $0; sub(/^[^=]*=/, "", v); gsub(/^\047|\047$/, "", v); print v; got = 1 } }
		END { exit !got }'
	;;
set)
	_left=${1%%=*}; _val=${1#*=}
	_pkg=${_left%%.*}; _rest=${_left#*.}
	_f=$(cfgfile "$_pkg")
	[ -f "$_f" ] || exit 1
	case "$_rest" in
	*.*)
		_sec=${_rest%%.*}; _opt=${_rest#*.}
		awk -v sec="$_sec" -v opt="$_opt" -v val="$_val" '
			/^[ \t]*config[ \t]/ {
				if (inb && !done) { print "\toption " opt " \047" val "\047"; done = 1 }
				inb = 0
				n = split($0, q, "\047")
				if (n >= 2 && q[2] == sec) { inb = 1; seen = 1 }
				print; next
			}
			inb && /^[ \t]*(option|list)[ \t]/ {
				ln = $0; sub(/^[ \t]+/, "", ln)
				split(ln, f, /[ \t]+/)
				if (f[2] == opt) { print "\toption " opt " \047" val "\047"; done = 1; next }
			}
			{ print }
			END { if (inb && !done) print "\toption " opt " \047" val "\047"; exit !seen }
		' "$_f" >"$_f.new" && mv "$_f.new" "$_f" || { rm -f "$_f.new"; exit 1; }
		;;
	*)
		# 段赋值 pkg.sec=type：不存在则创建（bootstrap/init 建新段靠这一步）。
		if showpkg "$_pkg" 2>/dev/null | grep -q "^$_pkg\\.$_rest="; then
			:
		else
			printf "\nconfig %s '%s'\n" "$_val" "$_rest" >>"$_f" || exit 1
		fi
		;;
	esac
	;;
delete)
	[ "${FAKE_UCI_FAIL_DELETE:-0}" = "1" ] && exit 1
	_pkg=${1%%.*}; _rest=${1#*.}
	_f=$(cfgfile "$_pkg")
	[ -f "$_f" ] || exit 1
	case "$_rest" in
	*.*)
		_sec=${_rest%%.*}; _opt=${_rest#*.}
		awk -v sec="$_sec" -v opt="$_opt" '
			/^[ \t]*config[ \t]/ {
				n = split($0, q, "\047")
				inb = (n >= 2 && q[2] == sec)
				print; next
			}
			inb && /^[ \t]*(option|list)[ \t]/ {
				ln = $0; sub(/^[ \t]+/, "", ln)
				split(ln, f, /[ \t]+/)
				if (f[2] == opt) { found = 1; next }
			}
			{ print }
			END { exit !found }
		' "$_f" >"$_f.new"
		;;
	*)
		awk -v sec="$_rest" '
			/^[ \t]*config[ \t]/ {
				if (inb) inb = 0
				n = split($0, q, "\047")
				if (n >= 2 && q[2] == sec) { inb = 1; found = 1; next }
				print; next
			}
			{ if (!inb) print }
			END { exit !found }
		' "$_f" >"$_f.new"
		;;
	esac
	if [ "$?" -ne 0 ]; then rm -f "$_f.new"; exit 1; fi
	mv "$_f.new" "$_f"
	;;
add_list)
	_left=${1%%=*}; _val=${1#*=}
	_pkg=${_left%%.*}; _rest=${_left#*.}; _sec=${_rest%%.*}; _opt=${_rest#*.}
	_f=$(cfgfile "$_pkg")
	[ -f "$_f" ] || exit 1
	awk -v sec="$_sec" -v opt="$_opt" -v val="$_val" '
		function emit() { print "\tlist " opt " \047" val "\047" }
		/^[ \t]*config[ \t]/ {
			if (inb) { emit(); inb = 0 }
			n = split($0, q, "\047")
			if (n >= 2 && q[2] == sec) { inb = 1; seen = 1 }
			print; next
		}
		{ print }
		END { if (inb) emit(); exit !seen }
	' "$_f" >"$_f.new"
	if [ "$?" -ne 0 ]; then rm -f "$_f.new"; exit 1; fi
	mv "$_f.new" "$_f"
	;;
commit)
	if [ -n "$CONFDIR" ]; then :; else
		[ -f "$S/global_delta" ] || exit 0
		while IFS= read -r _dl || [ -n "$_dl" ]; do
			[ -n "$_dl" ] || continue
			"$0" set "$_dl" || exit 1
		done <"$S/global_delta"
		: >"$S/global_delta"
	fi
	;;
revert) : ;;
*) exit 1 ;;
esac
FAKEUCI
chmod +x "$R5/bin/uci"
PATH="$R5/bin:$PATH"
export PATH
FAKE_UCI_STATE=$R5/s
FAKE_UCI_CONFDIR=$R5/etc
export FAKE_UCI_STATE FAKE_UCI_CONFDIR
CFG_MWAN3=$R5/etc/mwan3
WORK=$R5/work
STATE_DIR=$R5/state
eval "$(extract "$SRC" _uci_txn_run)"
eval "$(extract "$SRC" uci)"
eval "$(extract "$SRC" _uci_txn_begin)"
eval "$(extract "$SRC" _uci_txn_commit)"
eval "$(extract "$SRC" _uci_txn_unchanged)"
eval "$(extract "$SRC" _uci_txn_install)"
eval "$(extract "$SRC" _uci_txn_end)"
eval "$(extract "$SRC" _mwan3_atomic_install)"
eval "$(extract "$SRC" _uci_drop_opt)"
eval "$(extract "$SRC" _uci_init)"
eval "$(extract "$SRC" _init_member_name)"
eval "$(extract "$SRC" _init_apply_bind)"
eval "$(extract "$SRC" _bt_apply)"
eval "$(extract "$SRC" _ts_text)"

# 净机配置：只有 globals 与一个未带标记的 wanb 接口，没有任何 policy/member。
r5_reset_cfg() {
	cat >"$CFG_MWAN3" <<'EOF'
config globals 'globals'
	option mmx_mask '0x3F00'

config interface 'wanb'
	option metric '7'
EOF
	cp "$CFG_MWAN3" "$R5/s/config/mwan3"
	: >"$R5/s/global_delta"
	: >"$R5/s/calls.log"
}
r5_seed_marked_policy() {
	cat >>"$CFG_MWAN3" <<'EOF'

config policy 'wan'
	option isp_split '1'
	list use_member 'isp_split_wan_old'

config member 'isp_split_wan_old'
	option interface 'wanb'
	option isp_split '1'
EOF
	cp "$CFG_MWAN3" "$R5/s/config/mwan3"
}

# R5-1a：净机首次 init --bind。旧写法在"清理旧 use_member"处 die。
r5_reset_cfg
_uci_txn_begin mwan3 || ng "R5-1 无法建立私有事务"
_r51a=0
if ( _init_apply_bind wan wan ) >"$R5/last.log" 2>&1; then
	_r51a=1
fi
if [ "$_r51a" = "1" ] && _uci_txn_commit && _uci_txn_install; then
	if grep -q "^config policy 'wan'" "$CFG_MWAN3" &&
		grep -q "^config member 'isp_split_wan_m1'" "$CFG_MWAN3" &&
		[ "$(grep -c "use_member 'isp_split_wan_m1'" "$CFG_MWAN3")" = "1" ] &&
		! grep -q '^option use_member' "$CFG_MWAN3"; then
		ok "R5-1a 净机首次 init --bind 建成 policy+member（不再因 delete 不存在项失败）"
	else
		ng "R5-1a 正式配置里没有按预期新增策略/成员"
		sed 's/^/    /' "$CFG_MWAN3"
	fi
else
	ng "R5-1a 净机首次 init --bind 仍失败（rc=$_r51a）"
	sed 's/^/    /' "$R5/last.log" | tail -6
fi
_uci_txn_end

# R5-1b：同名带标记策略已存在旧 use_member 时，必须真的替换而不是叠加。
r5_reset_cfg
r5_seed_marked_policy
_uci_txn_begin mwan3 || ng "R5-1 无法建立私有事务"
_r51b=0
if ( _init_apply_bind wan wan ) >"$R5/last.log" 2>&1; then
	_r51b=1
fi
if [ "$_r51b" = "1" ] && _uci_txn_commit && _uci_txn_install; then
	if [ "$(grep -c "use_member 'isp_split_wan_m1'" "$CFG_MWAN3")" = "1" ] &&
		! grep -q "use_member 'isp_split_wan_old'" "$CFG_MWAN3"; then
		ok "R5-1b 已存在的旧 use_member 仍被真正清掉（只留新成员）"
	else
		ng "R5-1b 旧 use_member 未被替换"
		sed 's/^/    /' "$CFG_MWAN3"
	fi
else
	ng "R5-1b 幂等更新失败（rc=$_r51b）"
	sed 's/^/    /' "$R5/last.log" | tail -6
fi
_uci_txn_end

# R5-1c：真失败不能被当成"已不存在"吞掉：delete 返回错误时必须中止且不落盘。
r5_reset_cfg
r5_seed_marked_policy
_before51=$(md5sum "$CFG_MWAN3" | awk '{ print $1 }')
_uci_txn_begin mwan3 || ng "R5-1 无法建立私有事务"
FAKE_UCI_FAIL_DELETE=1
export FAKE_UCI_FAIL_DELETE
_r51c=0
if ( _init_apply_bind wan wan ) >"$R5/last.log" 2>&1; then
	_r51c=1
fi
unset FAKE_UCI_FAIL_DELETE
_uci_txn_end
_after51=$(md5sum "$CFG_MWAN3" | awk '{ print $1 }')
if [ "$_r51c" = "0" ] && [ "$_before51" = "$_after51" ]; then
	ok "R5-1c 存在的选项删不掉时仍中止，正式配置未改动"
else
	ng "R5-1c 真失败被静默吞掉（rc=$_r51c）"
fi

# R5-2：净机 bootstrap 新建接口。旧写法对不存在的 track_ip 执行
# delete 并 || return 1，计划里第一个 interface 段就失败。
r5_reset_cfg
BT_TRACK="1.1.1.1 8.8.8.8"
BT_CREATE="interface|wan|wan
member|wan_m1_w1|wan
policy|balanced|wan_m1_w1"
_r52=0
if ( _bt_apply ) >"$R5/last.log" 2>&1; then
	_r52=1
fi
if [ "$_r52" = "1" ] &&
	grep -q "^config interface 'wan'" "$CFG_MWAN3" &&
	grep -q "list track_ip '1.1.1.1'" "$CFG_MWAN3" &&
	grep -q "list track_ip '8.8.8.8'" "$CFG_MWAN3" &&
	grep -q "^config member 'wan_m1_w1'" "$CFG_MWAN3" &&
	grep -q "^config policy 'balanced'" "$CFG_MWAN3" &&
	grep -q "use_member 'wan_m1_w1'" "$CFG_MWAN3"; then
	ok "R5-2 净机 bootstrap 新建接口+成员+策略段成功（track_ip 先查存在再删）"
else
	ng "R5-2 净机 bootstrap 失败（rc=$_r52）"
	sed 's/^/    /' "$R5/last.log" | tail -6
fi

echo "== R5-3 bootstrap --rollback 私有事务：管理员 delta 不被捎带提交"
R5T=$TMP/r5t
mkdir -p "$R5T/base/work" "$R5T/etc/config" "$R5T/s/config"
C=$R5T/etc/config/mwan3
r5t_seed() {
	cat >"$C" <<'EOF'
config globals 'globals'
	option mmx_mask '0x3F00'

config interface 'wanb'
	option metric '7'

config policy 'pol_a'
	option isp_split '1'
	list use_member 'isp_split_wan_m1'

config member 'isp_split_wan_m1'
	option interface 'wan'
	option isp_split '1'

config interface 'wan'
	option isp_split '1'

config rule 'rule_a'
	option isp_split '1'
	option use_policy 'pol_a'
EOF
	printf 'mwan3.wanb.metric=77\n' >"$R5T/s/global_delta"
	cp "$C" "$R5T/s/config/mwan3"
	: >"$R5T/s/calls.log"
}
r5t_run() { # $1=1 打开私有事务
	FAKE_UCI_STATE=$R5T/s FAKE_UCI_CONFDIR=$R5T/etc/config \
		ISP_SPLIT_DESTDIR=$R5T ISP_SPLIT_BASE=$R5T/base \
		ISP_SPLIT_MWAN3=$C MWAN3_SERVICE=$R5T/no-such-service \
		ISP_SPLIT_UCI_TXN=$1 \
		sh "$LIB/teardown.sh" mwan3 --i-know-what-im-doing >"$R5T/out.log" 2>&1
}

# 对照组：不打开私有事务（= 旧路径）时，管理员 delta 会被全局 commit
# 捎带落盘——这正是 R5-3 要修的 B8 尾巴。替身必须忠实复现，否则本组
# 断言没有意义。
r5t_seed
r5t_run 0
_rc0=$?
if [ "$_rc0" -eq 0 ] && grep -q "option metric '77'" "$C"; then
	ok "R5-3 对照：全局 commit 会把管理员未提交 delta 一并落盘（旧路径）"
else
	ng "R5-3 对照未能复现全局 commit 捎带 delta（rc=$_rc0）"
fi

r5t_seed
_delta_before=$(md5sum "$R5T/s/global_delta" | awk '{ print $1 }')
r5t_run 1
_rc1=$?
_delta_after=$(md5sum "$R5T/s/global_delta" | awk '{ print $1 }')
if [ "$_rc1" -eq 0 ] && ! grep -q isp_split "$C" &&
	grep -q "option metric '7'" "$C" && [ "$_delta_before" = "$_delta_after" ]; then
	ok "R5-3 私有事务回滚：标记段删净，管理员 delta 逐字节不变"
else
	ng "R5-3 私有事务回滚失败（rc=$_rc1 delta_same=$([ "$_delta_before" = "$_delta_after" ] && echo yes || echo no)）"
	sed 's/^/    /' "$R5T/out.log" | tail -8
	sed 's/^/    /' "$C"
fi
if [ "$(grep -c '^GLOBAL|' "$R5T/s/calls.log")" = "0" ] &&
	grep -q '|.*mwan3_txn_' "$R5T/s/calls.log" &&
	! ls "$R5T/base/work" 2>/dev/null | grep -q '^uci-txn'; then
	ok "R5-3 回滚全部 uci 调用走私有 confdir/临时包名，事务目录已清理"
else
	ng "R5-3 有调用绕过私有事务"
	sed 's/^/    /' "$R5T/s/calls.log"
fi

# R5-3b：真实入口 `isp-split bootstrap --rollback --yes`（主脚本 → teardown）。
# 断言主线：私有事务确实被主脚本打开（calls.log 里没有全局 commit），
# 管理员 delta 逐字节不变，标记段删净、手配段保留。
r5t_seed
printf 'ISP_TABLE="\nchinatelecom:isp_tel:wan_only:1\n"\nDNS_TABLE=""\n' >"$R5T/conf"
_delta_before=$(md5sum "$R5T/s/global_delta" | awk '{ print $1 }')
FAKE_UCI_STATE=$R5T/s FAKE_UCI_CONFDIR=$R5T/etc/config \
	ISP_SPLIT_BASE=$R5T/base ISP_SPLIT_CONF=$R5T/conf ISP_SPLIT_LIB=$LIB \
	ISP_SPLIT_MWAN3=$C MWAN3_SERVICE=$R5T/no-such-service \
	sh "$SRC" bootstrap --rollback --yes >"$R5T/s5.log" 2>&1
_rc=$?
_delta_after=$(md5sum "$R5T/s/global_delta" | awk '{ print $1 }')
if [ "$_rc" -eq 0 ] && ! grep -q isp_split "$C" &&
	grep -q "option metric '7'" "$C" && [ "$_delta_before" = "$_delta_after" ] &&
	! grep -q '^GLOBAL|commit' "$R5T/s/calls.log"; then
	ok "R5-3b 真实 bootstrap --rollback 入口走私有事务（无全局 commit，delta 不变）"
else
	ng "R5-3b bootstrap --rollback 入口仍走全局 commit（rc=$_rc）"
	sed 's/^/    /' "$R5T/s5.log" | tail -8
	sed 's/^/    /' "$R5T/s/calls.log" | tail -6
fi

# 后续测试不依赖 R5 的 uci 替身，恢复 PATH 与变量。
PATH=${PATH#"$R5/bin:"}
export PATH

echo "== A5/C10 doctor 位段：十进制掩码 + 算术注入"
eval "$(extract "$DOC" _doc_dec_norm)"
eval "$(extract "$DOC" _doc_hex)"
eval "$(extract "$DOC" _doc_hx)"
_v=$(_doc_hex 0x3F00)
[ "$_v" = "16128" ] && ok "A5-1 0x3F00 -> 16128" || ng "A5-1 0x3F00 -> $_v"
_v=$(_doc_hex 16128)
[ "$_v" = "16128" ] && ok "A5-2 十进制 16128 不再被静默转 0" || ng "A5-2 十进制掩码 -> $_v（期望 16128）"
_v=$(_doc_hex 010)
[ "$_v" = "10" ] && ok "R2-A5a 前导零 010 按十进制算 10（不再变 8）" || ng "R2-A5a 010 -> $_v（期望 10）"
_v=$(_doc_hex 08)
[ "$_v" = "8" ] && ok "R2-A5a 08 不再触发八进制算术错误" || ng "R2-A5a 08 -> $_v"
_v=$(_doc_hex 4294967295)
[ "$_v" = "4294967295" ] && ok "R2-A5a 32 位掩码上界 0xffffffff 可用" || ng "R2-A5a 4294967295 -> $_v"
_doc_hex 4294967296 >"$TMP/a5-out" 2>/dev/null
_v=$(cat "$TMP/a5-out")
[ "$_v" = "0" ] && [ "${DOC_HEX_BAD:-0}" = "1" ] &&
	ok "R2-A5a 超界掩码显式标记诊断不可用" || ng "R2-A5a 超界掩码被静默接受（$_v flag=${DOC_HEX_BAD:-?}）"
_v=$(_doc_hex '0x100,')
[ "$_v" = "0" ] && ok "C10-1 nft 尾随字符 0x100, 被拒（不再崩/误算）" || ng "C10-1 0x100, -> $_v"
_v=$(_doc_hex '1+1')
[ "$_v" = "0" ] && ok "C10-2 表达式 1+1 被拒" || ng "C10-2 1+1 -> $_v"
_side=0
_doc_hx 'side=1' >/dev/null 2>&1
[ "$HEX" = "0" ] && [ "$_side" = "0" ] &&
	ok "C10-3 \$(( )) 不再被注入改写变量" || ng "C10-3 算术注入仍可执行"
_doc_hx 0x3f00
[ "$HEX" = "16128" ] && ok "C10-4 _doc_hx 正常路径不变" || ng "C10-4 _doc_hx 0x3f00 -> $HEX"

echo "== A6/R2-9 总量熔断：上限前 / 恰好上限 / 上限后 + 单集合边界"
ADDR_LIMIT=1073741824
_force=0
A6=$TMP/a6
DATA=$A6/data
WORK=$A6/work
mkdir -p "$DATA" "$WORK/out.new"
_awk_guard=$(sed -n "/^\t_awk_guard='$/,/^\t'$/p" "$SRC" | sed '1d;$d')
eval "$(extract_nested "$SRC" _addr_sum)"
eval "$(extract_nested "$SRC" _addr_collect_new)"
eval "$(extract_nested "$SRC" _addr_collect_old)"
eval "$(extract_nested "$SRC" _fetch_guard)"
A6_BLOCK=$(extract_region "$SRC" '_addr_sum() {' '_sets_prev=')
foreach_enabled() {
	_cb=$1
	for _s in $FIX_ENABLED; do
		$_cb "$_s" "isp_${_s}" wan_only
	done
}
FIX_ENABLED=clang
_a6_case() { # <期望rc> <内容...>
	_a6_want=$1
	shift
	: >"$WORK/out.new/clang.txt"
	for _l in "$@"; do printf '%s\n' "$_l" >>"$WORK/out.new/clang.txt"; done
	( eval "$A6_BLOCK" ) >"$A6/run.log" 2>&1
	_a6_rc=$?
	[ "$_a6_rc" = "$_a6_want" ]
}

if _a6_case 0 '0.0.0.0/3' '64.0.0.0/4'; then
	ok "A6-4 上限前（805306368 < 2^30）放行"
else
	ng "A6-4 上限前被误拒"
fi
if _a6_case 0 '0.0.0.0/2'; then
	ok "A6-5 恰好 2^30 放行（恢复 v0.4.1 严格大于语义）"
else
	ng "A6-5 恰好 2^30 被拒（0.4.1 兼容回归）"
fi
if _a6_case 9 '0.0.0.0/2' '192.0.2.0/32' &&
	grep -q '1073741825' "$A6/run.log"; then
	ok "A6-6 上限后（2^30+1）拒绝，并报出精确总量"
else
	ng "A6-6 上限后未拒绝/未报精确总量"
	cat "$A6/run.log"
fi
_force=1
_a6_case 0 '0.0.0.0/2' '192.0.2.0/32' &&
	ok "A6-7 ISP_SPLIT_FORCE_FETCH=1 显式放行" || ng "A6-7 强制放行失效"
_force=0

# 单集合：恰好 2^31 允许（严格大于），2^32 拒绝，计算失败单独报错。
_a6_single() {
	: >"$WORK/out.new/clang.txt"
	printf '%s\n' "$1" >"$WORK/out.new/clang.txt"
	( _fetch_guard clang isp_clang ) >"$A6/single.log" 2>&1
}
if _a6_single '0.0.0.0/1'; then
	ok "A6-8 单集合恰好 2^31 放行（严格大于）"
else
	ng "A6-8 单集合 2^31 被拒"
fi
if ! _a6_single '0.0.0.0/0'; then
	ok "A6-9 单集合 2^32 被拒"
else
	ng "A6-9 单集合 2^32 未被拒"
fi
if [ "$(id -u)" = "0" ]; then
	echo "  - 计算失败用例跳过（root 读得动 chmod 000）"
else
	: >"$WORK/out.new/clang.txt"
	printf '0.0.0.0/1\n' >"$WORK/out.new/clang.txt"
	chmod 000 "$WORK/out.new/clang.txt"
	( _fetch_guard clang isp_clang ) >"$A6/fail.log" 2>&1
	_rc=$?
	chmod 644 "$WORK/out.new/clang.txt"
	if [ "$_rc" -ne 0 ] && grep -q '无法计算集合' "$A6/fail.log"; then
		ok "A6-10 awk 计算失败单独报错（不当成「未超限」放行）"
	else
		ng "A6-10 计算失败被静默放行（rc=$_rc）"
	fi
fi

echo "== C9/R3-6 awk 兼容：三解释器真跑、输出逐字节一致"
_r_bb=$(awk -f "$LIB/cidr2range.awk" <<'EOF'
128.0.0.0/8
EOF
)
if [ "$_r_bb" = "2147483648 2164260863" ]; then
	ok "C9-1 cidr2range 用整数移位等价实现（无 2^ 依赖），128/8 结果正确"
else
	ng "C9-1 cidr2range 输出异常: $_r_bb"
fi
if ! grep -q '2 \^ (32 - len)' "$LIB/cidr2range.awk"; then
	ok "C9-2 cidr2range 不再使用 2^(32-len)"
else
	ng "C9-2 cidr2range 仍使用 2^"
fi

# R3-6：busybox 必须带 awk 子命令；每个解释器都必须真的产出文件，且内容正确。
printf '2147483648 2164260863\n' >"$TMP/c9-main.rng"
printf '2164260864 2164326399\n' >"$TMP/c9-vf.rng"
_interp_bad=""
_interp_run=0
for _a in busybox mawk gawk; do
	command -v "$_a" >/dev/null 2>&1 || continue
	_interp_run=$((_interp_run + 1))
	_out=$TMP/c9-out.$_a
	rm -f "$_out"
	if [ "$_a" = "busybox" ]; then
		busybox awk -v vf="$TMP/c9-vf.rng" -v outp="$_out" \
			-f "$LIB/ispdiff.awk" "$TMP/c9-main.rng" >/dev/null 2>&1
	else
		"$_a" -v vf="$TMP/c9-vf.rng" -v outp="$_out" \
			-f "$LIB/ispdiff.awk" "$TMP/c9-main.rng" >/dev/null 2>&1
	fi
	_rc=$?
	if [ "$_rc" -ne 0 ] || [ ! -s "$_out" ] ||
		! grep -qx '2147483648 2164260863' "$_out"; then
		_interp_bad="$_interp_bad $_a(rc=$_rc)"
	fi
done
if [ "$_interp_run" -ge 1 ] && [ -z "$_interp_bad" ]; then
	ok "C9-3/R3-6 $_interp_run 个解释器真跑 ispdiff，大数区间均为整数"
else
	ng "C9-3/R3-6 解释器未真跑或输出异常:$_interp_bad（跑了 $_interp_run 个）"
fi

# rules-splice：80-82 不得被当成 8082；R3-2 Tab 对齐/多端口；R2-10 引号内文本
RS=$TMP/rs
mkdir -p "$RS"
cat >"$RS/conf" <<'EOF'
config rule 'default_rule_v4'
	option dest_ip '0.0.0.0/0'
	option proto 'all'
	option use_policy 'balanced'

config rule 'range80'
	option dest_port '80-82'
	option proto 'tcp'
	option use_policy 'wan'

config rule 'p8082'
	option dest_port '8082'
	option proto 'tcp'
	option use_policy 'wan'

config rule 'tabbed'
	option dest_port '8082'	# Tab 对齐的行尾注释
	option proto 'tcp'
	option use_policy 'wan'

config rule 'multi'
	option dest_port '80	8082'
	option proto 'tcp'
	option use_policy 'wan'

config rule 'noteowner'
	option note "option isp_split '1'"
	option dest_port '9999'
	option proto 'tcp'
	option use_policy 'wan'
EOF
cat >"$RS/ins" <<'EOF'
config rule 'isp_split_1'
	option isp_split '1'
EOF
awk -v insert="$RS/ins" -v anchor='default_rule' -v pinports='8082' \
	-f "$LIB/rules-splice.awk" "$RS/conf" >"$RS/out" 2>/dev/null
if awk '/config rule .p8082./{ p = NR } /config rule .isp_split_1./{ s = NR } END { exit !(p && s && p < s) }' "$RS/out" &&
	awk '/config rule .range80./{ p = NR } /config rule .isp_split_1./{ s = NR } END { exit !(p && s && p > s) }' "$RS/out"; then
	ok "C9-4 端口钉线：8082 被提前、80-82 不再被误判成 8082"
else
	ng "C9-4 端口范围仍被拼成 8082（钉线顺序错误）"
	sed 's/^/    /' "$RS/out"
fi
if awk '/config rule .tabbed./{ p = NR } /config rule .isp_split_1./{ s = NR } END { exit !(p && s && p < s) }' "$RS/out" &&
	awk '/config rule .multi./{ p = NR } /config rule .isp_split_1./{ s = NR } END { exit !(p && s && p < s) }' "$RS/out"; then
	ok "R3-2 Tab 对齐尾注 / Tab 分隔多端口仍能命中钉线（不再静默失配）"
else
	ng "R3-2 Tab 尾注或多端口导致钉线失效"
	sed 's/^/    /' "$RS/out"
fi
if grep -q "config rule 'noteowner'" "$RS/out"; then
	ok "R2-10 option note \"option isp_split '1'\" 不再被误判成本工具的块"
else
	ng "R2-10 引号内提到 isp_split 的用户规则被删除"
fi
cat >"$RS/conf2" <<'EOF'
config rule 'admin'
	option dest_port '8080'
	option proto 'tcp' # option isp_split '1' 只是注释
	option use_policy 'wan'

config rule 'default_rule_v4'
	option dest_ip '0.0.0.0/0'
	option use_policy 'balanced'
EOF
awk -v insert="$RS/ins" -v anchor='default_rule' -f "$LIB/rules-splice.awk" \
	"$RS/conf2" >"$RS/out2" 2>/dev/null
if grep -q "config rule 'admin'" "$RS/out2"; then
	ok "C9-5 行尾注释里的 isp_split 不再让用户规则被误删"
else
	ng "C9-5 行尾注释仍导致用户规则被删"
fi

echo "== C13/R2-13 失败日期与计数：失败/成功/再失败/中断重试"
ST=$TMP/state
mkdir -p "$ST/state"
STATE_DIR=$ST/state
SOURCE_STATE=$STATE_DIR/sources.tsv
eval "$(extract "$SRC" _state_faildate_file)"
eval "$(extract "$SRC" _state_get)"
eval "$(extract "$SRC" _state_fail_date_set)"
eval "$(extract "$SRC" _state_fail_plus)"
eval "$(extract "$SRC" _state_put)"
printf 'clang\tprimary\t1780000000\t0\t0.900\t正常\n' >"$SOURCE_STATE"
_fd_date() { awk -F '\t' -v n=clang '$1 == n { print $2 }' "$(_state_faildate_file)"; }
_fd_cnt() { awk -F '\t' -v n=clang '$1 == n { print $3 }' "$(_state_faildate_file)"; }
date() {
	if [ "${1:-}" = "+%Y%m%d" ]; then
		printf '%s\n' "$FIX_DAY"
	else
		command date "$@"
	fi
}
FIX_DAY=20261213
_c1=$(_state_fail_plus clang primary "down")
_c2=$(_state_fail_plus clang primary "down")
if [ "$_c1" = "1" ] && [ "$_c2" = "1" ] && [ "$(_fd_cnt)" = "1" ] && [ "$(_fd_date)" = "$FIX_DAY" ]; then
	ok "C13-1 同日多次失败只计一次（日期+计数同一记录）"
else
	ng "C13-1 同日失败计数错误（$_c1/$_c2 date=$(_fd_date) cnt=$(_fd_cnt)）"
fi
_state_put clang primary 1780000001 0 0.900 "正常"
if [ "$(_state_get clang fail)" = "0" ] && [ -z "$(_fd_date)" ]; then
	ok "C13-2 成功清零同时清空失败日期（不留残余）"
else
	ng "C13-2 成功后失败日期残留（date=$(_fd_date) fail=$(_state_get clang fail)）"
fi
_c3=$(_state_fail_plus clang primary "down")
if [ "$_c3" = "1" ] && [ "$(_fd_date)" = "$FIX_DAY" ]; then
	ok "C13-3 成功→同日再失败重新计 1（旧实现因日期残留计成 0）"
else
	ng "C13-3 成功后再失败计数错误（count=$_c3 date=$(_fd_date)）"
fi
# 中断重试：模拟权威记录已发布、六列视图还没刷新的崩溃现场。
rm -f "$SOURCE_STATE"
_c4=$(_state_fail_plus clang primary "down")
_state_put clang primary 1780000002 0 0.900 "正常"
_cols=$(awk -F '\t' '{ print NF }' "$SOURCE_STATE")
if [ "$_c4" = "1" ] && [ "$_cols" = "6" ]; then
	ok "C13-4 中断重试：权威记录可读、六列兼容视图仍为 6 列"
else
	ng "C13-4 中断重试状态错误（count=$_c4 cols=$_cols）"
fi

echo "== R3-5 无 libm awk：CGNAT/私网判定不用 2^k"
eval "$(extract "$SRC" _lc_ip_valid)"
eval "$(extract "$SRC" _lc_in_net)"
eval "$(extract "$SRC" _lc_ip_class)"
_REAL_AWK=$(command -v awk)
mkdir -p "$TMP/no-caret-awk"
cat >"$TMP/no-caret-awk/awk" <<EOF
#!/bin/sh
for _a in "\$@"; do
	case "\$_a" in
	*'^ ('* | *'^('*) echo "awk: '^' operator not supported (no libm)" >&2; exit 2 ;;
	esac
done
exec "$_REAL_AWK" "\$@"
EOF
chmod +x "$TMP/no-caret-awk/awk"
_cls() { PATH="$TMP/no-caret-awk:$PATH" _lc_ip_class "$1"; }
if [ "$(_cls 100.64.0.1)" = "cgnat" ] && [ "$(_cls 10.1.2.3)" = "private" ] &&
	[ "$(_cls 172.16.5.4)" = "private" ] && [ "$(_cls 192.168.1.1)" = "private" ] &&
	[ "$(_cls 8.8.8.8)" = "public" ]; then
	ok "R3-5 无 '^' 的 awk 下 CGNAT/私网/公网判定全部正确"
else
	ng "R3-5 无 libm 时误判（cgnat=$(_cls 100.64.0.1) private=$(_cls 10.1.2.3) public=$(_cls 8.8.8.8)）"
fi
_kgap=$(extract "$SRC" _sg_sets_ranges | grep -v '^[[:space:]]*#')
_kin=$(extract "$SRC" _lc_in_net | grep -v '^[[:space:]]*#')
if ! printf '%s' "$_kgap" | grep -Eq '2[[:space:]]*\^|\^[[:space:]]*\(' &&
	! grep -v '^[[:space:]]*#' "$LIB/build.sh" | grep -Eq '2[[:space:]]*\^' &&
	! printf '%s' "$_kin" | grep -Eq '2[[:space:]]*\^|\^[[:space:]]*\('; then
	ok "R3-5 _set_gap_ranges / _lc_in_net / build.sh 均已去掉 2^k"
else
	ng "R3-5 仍有 2^k 依赖"
fi

echo "== R4 selftest/export 持锁、批文件写入、export 先验路径"
if extract "$SRC" cmd_selftest | grep -q '_op_lock_acquire' &&
	extract "$SRC" cmd_export | grep -q '_op_lock_acquire'; then
	ok "R4 selftest/export 与 apply 共用操作锁（不再改写共享渲染产物）"
else
	ng "R4 selftest/export 未进操作锁"
fi
eval "$(extract "$SRC" _gen_batch)"
foreach_enabled() { return 0; }
_gen_batch "$TMP/no-such-dir/batch.nft" mwan3
_rc=$?
[ "$_rc" -ne 0 ] && ok "R4 批文件首段写入失败时 _gen_batch 返回非 0" ||
	ng "R4 批文件写入失败仍返回成功"
if _prune_see=$(extract "$SRC" _prune_batch_files) &&
	printf '%s' "$_prune_see" | grep -q 'tail -n +5'; then
	ok "R4 历史批文件/.err 限制保留数量（tail -n +5）"
else
	ng "R4 失败遗留批文件无上限"
fi
eval "$(extract "$SRC" _export_resolve_target)"
mkdir -p "$TMP/exp"
ln -sfn /etc "$TMP/exp/link-etc"
_res=$(_export_resolve_target "$TMP/exp/link-etc/config/isp-split-test")
if [ "$_res" = "/etc/config/isp-split-test" ] && [ ! -e /etc/config/isp-split-test ]; then
	ok "R4 export 在 mkdir 之前解析真实路径（/etc/config 会在创建前被拒）"
else
	ng "R4 export 路径解析错误（$_res）"
fi
mkdir -p "$TMP/exp/rel/sub"
_rel=$(cd "$TMP/exp/rel" && _export_resolve_target rel/sub)
if [ "$_rel" = "$(cd "$TMP/exp/rel" && pwd -P)/rel/sub" ]; then
	ok "R4 export 相对路径先转绝对（不会在找父目录时死循环）"
else
	ng "R4 export 相对路径解析错误（$_rel）"
fi

echo "== R2-11/R3-1 wizard.js（node 真跑）"
if command -v node >/dev/null 2>&1; then
	if node "$ROOT/tests/wizard-token.js" "$ROOT/luci-app-isp-split/htdocs/luci-static/resources/view/isp-split/wizard.js"; then
		ok "R2-11/R3-1 wizard token 与净机 gate 子测试全过"
	else
		ng "R2-11/R3-1 wizard 子测试失败"
	fi
else
	echo "  - 未安装 node，跳过 wizard 子测试"
fi

echo
printf '通过 %s 项，失败 %s 项\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
