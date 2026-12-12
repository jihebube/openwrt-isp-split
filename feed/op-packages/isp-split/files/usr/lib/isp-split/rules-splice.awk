# 把运营商分流规则块插入 /etc/config/mwan3 的正确位置
#
# 为什么不直接 uci add：
#   mwan3 按配置文件中的顺序渲染 nft 规则链（first-match），而 uci add 只能追加到末尾。
#   追加的规则必然排在 default_rule 之后，永远匹配不到 —— 等于白装。
#
# 用法：
#   awk -v insert=<规则片段文件> -v anchor=<锚点正则> -f rules-splice.awk /etc/config/mwan3
#
# 行为：
#   1. 只删掉带精确标记 option isp_split '1' 的本工具规则块
#      （不再按 isp_ 前缀或注释里的 isp_split 字符串判定，避免误删用户规则）
#   2. 在第一个匹配 anchor 的 rule 块之前插入 insert 文件内容
#   3. 找不到锚点且 insert 非空时，输出警告到 stderr 并以 3 退出，
#      绝不静默追加到链尾（追加在 catch-all 之后永远不命中）
#   4. 端口钉线优先（fix42 D4）：-v pinports="4483 8082" 时，命中这些端口的
#      用户 rule 块会被**搬到本规则块之前**。mwan3_rules 是 first-match，
#      集合规则一旦先命中，后面的端口钉线就永远不生效（生产实证：B 站回退
#      8082 那天，用户那条 dest_port 规则形同摆设）。只搬命中声明端口的块，
#      其它用户规则的相对顺序不动；pinports 为空时行为与旧版逐字节一致。
#
# 注意：awk 函数除首参外多写的形参才是局部变量，务必写全，否则污染全局。

function blocktext(i,	e,	j, t, s) {
	e = (i < nb) ? bs[i + 1] - 1 : NR
	t = ""
	# 只拼接块内的 option/list 行。块间注释、空行不能算进前一个块，
	# 否则一段含 isp_split 字样的注释就会把上面的用户规则误判成我们的。
	# AUDIT-FIX-C9: 行尾 # 注释要剥掉——`option foo '1' # option isp_split '1'`
	# 这种注释会让 is_ours() 误判成"本工具的规则块"并把它删掉。
	for (j = bs[i]; j <= e; j++)
		if (line[j] ~ /^[[:space:]]*(option|list)[[:space:]]/) {
			s = line[j]
			sub(/#.*/, "", s)
			t = t " " s
		}
	return t
}

function is_ours(i,	t) {
	if (bt[i] != "rule")
		return 0
	t = blocktext(i)
	if (t ~ /option[[:space:]]+isp_split[[:space:]]+['"]1['"]/)
		return 1
	return 0
}

# 端口/端口范围 -> 区间表 PINI[]/PINJ[]（BEGIN 里灌）
# AUDIT-FIX-C9: 旧实现 gsub(/[^0-9]/,"",p) 把 "80-82" 拼成 "8082"，端口范围的
# 语义被吃掉（44-83 -> 4483），钉线判断于是漏搬或错搬。现在一律按 [起,止]
# 区间处理：80-82 与 pinports 里的 81 能正确命中，8082 不会误命中。
function pin_add(tok,	pr, a, b, t) {
	if (tok ~ /^[0-9]+$/) {
		a = tok + 0
		b = a
	} else if (tok ~ /^[0-9]+[-:][0-9]+$/) {
		split(tok, pr, /[-:]/)
		a = pr[1] + 0
		b = pr[2] + 0
		if (a > b) { t = a; a = b; b = t }
	} else {
		# 服务名（http/https…）或空串：与旧版一致，忽略
		return
	}
	PINI[++npin] = a
	PINJ[npin] = b
}

# 区间 [a,b] 是否与任一钉线端口区间相交
function pin_hit(a, b,	i) {
	for (i = 1; i <= npin; i++)
		if (a <= PINJ[i] && b >= PINI[i])
			return 1
	return 0
}

function pin_wanted(pp,	arr, n, i,	p) {
	n = split(pp, arr, /[ ,]+/)
	for (i = 1; i <= n; i++) {
		p = arr[i]
		gsub(/['"]/, "", p)
		pin_add(p)
	}
}

# 该 rule 块是否声明了 pinports 里的端口（option/list dest_port|src_port）
function is_pin(i,	e,	j,	v,	n,	k,	arr,	p, a, b, t, pr) {
	if (bt[i] != "rule")
		return 0
	if (is_ours(i))
		return 0
	e = (i < nb) ? bs[i + 1] - 1 : NR
	for (j = bs[i]; j <= e; j++) {
		if (line[j] !~ /^[[:space:]]*(option|list)[[:space:]]+(dest_port|src_port)[[:space:]]/)
			continue
		v = line[j]
		# AUDIT-FIX-C9: 先剥行尾 # 注释，否则 `dest_port '80' # 8082` 的注释
		# 会被当成端口值，把不该搬的块搬走。
		sub(/#.*/, "", v)
		sub(/^[[:space:]]*(option|list)[[:space:]]+(dest_port|src_port)[[:space:]]+/, "", v)
		gsub(/['"]/, "", v)
		n = split(v, arr, /[ ,]+/)
		for (k = 1; k <= n; k++) {
			p = arr[k]
			if (p ~ /^[0-9]+$/) {
				a = p + 0
				b = a
			} else if (p ~ /^[0-9]+[-:][0-9]+$/) {
				split(p, pr, /[-:]/)
				a = pr[1] + 0
				b = pr[2] + 0
				if (a > b) { t = a; a = b; b = t }
			} else {
				continue
			}
			if (pin_hit(a, b))
				return 1
		}
	}
	return 0
}

function warn_no_anchor() {
	print "rules-splice.awk: 找不到锚点 '" anchor "'，拒绝把规则追加到链尾（inserted=0）" > "/dev/stderr"
}

BEGIN {
	if (insert == "") {
		print "rules-splice.awk: 缺少参数 -v insert=<规则片段文件>" > "/dev/stderr"
		exit 2
	}
	# 先读入待插入片段，顺便判断是否为空（卸载时 insert 为空是合法的）
	ni = 0
	while ((getline l < insert) > 0)
		ins[++ni] = l
	close(insert)
	pin_wanted(pinports)
}

{
	line[NR] = $0
	if ($1 == "config") {
		nb++
		bs[nb] = NR
		bt[nb] = $2
		bn[nb] = $3
	}
}

END {
	for (i = 1; i <= nb; i++) {
		gsub(/['\''"]/, "", bt[i])
		gsub(/['\''"]/, "", bn[i])
	}

	# 找锚点：第一个不是我们的、不是端口钉线、且匹配 anchor 的 rule 块。
	# 端口钉线块要留在本规则块**之前**，所以它们不参与锚点定位——否则第二次
	# 注入会把规则块插到钉线块之前，把刚修好的顺序又翻回去（非幂等）。
	aidx = 0
	for (i = 1; i <= nb && aidx == 0; i++) {
		if (bt[i] != "rule")
			continue
		if (is_ours(i))
			continue
		if (is_pin(i))
			continue
		# blocktext 只含 option/list 行；section 名（如 default_rule_v4）
		# 也要参与锚点匹配，否则默认锚点里的 default_rule 会失效。
		if (blocktext(i) ~ anchor || bn[i] ~ anchor)
			aidx = i
	}

	if (nb == 0) {
		if (ni > 0) {
			warn_no_anchor()
			exit 3
		}
		exit 0
	}

	# 文件头（第一个 config 之前的内容）
	for (j = 1; j < bs[1]; j++)
		print line[j]

	# D4：锚点之后、且命中 pinports 的钉线块，搬到本规则块之前。
	# 只在真的插入规则（ni>0）时搬；卸载（ni==0）保持原顺序不动。
	inserted = 0
	for (i = 1; i <= nb; i++) {
		if (is_ours(i))
			continue
		if (!inserted && i == aidx) {
			if (ni > 0) {
				for (k = aidx + 1; k <= nb; k++) {
					if (!is_pin(k))
						continue
					e = (k < nb) ? bs[k + 1] - 1 : NR
					for (j = bs[k]; j <= e; j++)
						print line[j]
				}
			}
			for (k = 1; k <= ni; k++)
				print ins[k]
			inserted = 1
		}
		if (ni > 0 && i > aidx && is_pin(i))
			continue
		e = (i < nb) ? bs[i + 1] - 1 : NR
		for (j = bs[i]; j <= e; j++)
			print line[j]
	}

	# 没有锚点：insert 为空（卸载）时原样输出；非空时拒绝追加
	if (!inserted && ni > 0) {
		warn_no_anchor()
		exit 3
	}
}
