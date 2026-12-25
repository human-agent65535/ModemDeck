package smstext

import (
	"regexp"
	"strings"
	"unicode"

	"github.com/human-agent65535/modemdeck/internal/textsearch"
)

// Code returns the one-time code in a message that arrived, as a person would
// type it in. It is empty if there is none or if it is not clear which it is: a
// wrong code is worse than none.
//
// A number is the code only if the text itself ties it to a label, as in "code:
// 1234", "the code for your order is 1234" or "1234 is your code".
func Code(text string) string {
	if match := siteBoundCode.FindStringSubmatch(text); match != nil && strings.ContainsAny(match[1], "0123456789") {
		return match[1]
	}
	m := readMessage(text)
	found := ""
	for _, label := range m.labels {
		number, code := m.codeOf(label)
		if code == "" || label.kind == someCode && offer.Match(m.folded) {
			continue
		}
		if m.oneOfSeveral(number) || found != "" && found != code {
			return ""
		}
		found = code
	}
	return found
}

// https://wicg.github.io/sms-one-time-codes/ defines this last line of a message.
var siteBoundCode = regexp.MustCompile(`(?:^|\n)@[^\s@]+\.[^\s@]+ #([0-9A-Za-z]{4,12})(?: %\S+)?\s*$`)

// A label is what a message calls a number.
type label struct {
	kind       labelKind
	start, end int
}

type labelKind int

const (
	// anotherNumber is an order number, a coupon, a hotline, an amount, the day until
	// which a code is valid: never a code.
	anotherNumber labelKind = iota
	// pickupCode gets a parcel or a meal. It may have parts, as in 8-2-1024.
	pickupCode
	oneTimeCode
	// someCode is just called a code, as coupons are too. Only digits count.
	someCode
)

type span struct{ start, end int }

// labelGroups says what kind of label each group of labelPattern finds.
var labelGroups = [...]labelKind{anotherNumber, pickupCode, pickupCode, oneTimeCode, oneTimeCode, someCode}

// labelPattern reads folded text: lower case, no accents. Two labels are only
// labels because of what comes next: 凭 in "collect it with 8-2-1024" and "ma" in
// "use ma 482913 to log in".
var labelPattern = regexp.MustCompile(
	`(` + words(
		`(?:promo(?:tion(?:al)?)?|coupon|discount|voucher|gift(?: card)?|referral|invit(?:e|ation)|offer|reward|zip|post(?:al)?|area|country|error|order|booking|reservation|reference|tracking|product|item|model|stock|sort|swift|branch|store|agent|course|class|student|staff|customer|client|member|tax|qr|bar|source|dress|gutschein|rabatt|aktions|fehler)[ -]codes?`,
		`codes? (?:postal|postaux|promo\w*|d[e'’] ?(?:reduction|parrainage|remise|suivi|reservation|reference|commande|erreur)|avantage|cadeau|client|agence|barres?)`,
		`codigos? (?:postal(?:es)?|promocional(?:es)?|qr|iban|d[eo] (?:descuento|desconto|promocion|promocao|cupon|cupom|pedido|reserva|error|erro|barras?|referencia|cliente|seguimiento|rastreo|rastreio|rastreamento)|del \w+)`,
		`clave (?:interbancaria|catastral|de (?:rastreo|producto))|ma (?:giao dich|gd|don(?: hang)?|khach hang)|so (?:tai khoan|tk|dien thoai|dt|hop dong)`,
		`(?:[a-z]+-?)?number|no|nr|[a-z]*nummer|numero|reference|ref|id|ending(?: in)?|hotline|support|phone|telefon\w*|tel|call|service client|stk|sdt|tong dai|lien he|goi|amount|betrag|montant(?: de)?|importe|monto|valor|so tien`,
		`valid(?: only)? (?:until|till|thru|through|to|for)|expir(?:es?|a|y|ation)(?: date)?(?: on| at| in| le| el| em)?|gultig(?: nur)? bis(?: zum)?|val(?:able|ide) jusqu['’]au`,
		`valid[oa] (?:hasta(?: el)?|ate(?: o)?)|(?:vence|caduca)(?: el| em)?|vencimiento|vencimento|caducidad|validade|het han|hieu luc (?:den|toi)|han (?:su )?dung|hsd`,
	) + `|有效(?:期[限間间]?|时间|時間|日期|至|到)(?:仅|僅|截[止至]|至|到)*|(?:截[止至]|到期)(?:时间|時間|日期?)?[至到]?|(?:[过過]期|失效)(?:时间|時間|日期)|有効期[限間]|期限[至到]?` +
		`|(?:クーポン|プロモーション|割引|招待|紹介|キャンペーン|優待|エラー|qr|バー|商品|店舗|証券|銘柄|国)コード` +
		`|[号號]码?|番号|下4桁|[末后後][四4][位码碼]|邮编|客服|联系|咨询|电话|電話|热线|專線|致电|拨打|回[复復覆]|金[额額])` +
		`|(` + words(
		`(?:pick-? ?up|collection|locker|delivery|parcel) (?:code|pin)|abhol-?(?:code|pin)|code (?:de )?(?:retrait|livraison)`,
		`codigo de (?:recogida|retiro|entrega|retirada|coleta|levantamento)|ma (?:nhan|lay|giao) hang|ma mo (?:tu|khoa)`,
	) + `|(?:取件|取货|提货|取餐|取票|取貨|提貨|領貨)(?:验证|驗證)?[码碼]|(?:自提|收货|签收|开箱|开柜|核销|提取)码|柜门密码|(?:受取|受け取り)用?(?:パスワード|コード|番号))` +
		`|(?:([凭憑]) ?["“「『【]?[a-z0-9]{1,3}-[a-z0-9])` +
		`|(` + words(
		`(?:verification|verify|security|authentication|authori[sz]ation|auth|activation|log-? ?in|sign-? ?in|sign-? ?on|access|one-? ?time|single-? ?use|temporary|sms|2fa|mfa|two-factor|safety|unlock|reset|recovery|registration|guard) (?:pass)?code|verification (?:number|pin)|passcode|one-? ?time (?:password|pin)|single-? ?use password|otp`,
		`(?:bestatigungs|verifizierungs|verifikations|sicherheits|pruf|freischalt|aktivierungs|zugangs|anmelde|login|einmal|sms|authentifizierungs|registrierungs|entsperr)-?code|einmal-?(?:pass|kenn)wort|(?:m|i|sms-?|push-?|photo-?|mobile-?)?tan`,
		`code (?:de |d['’])?(?:verification|securite|validation|activation|connexion|acces|authentification|sms|secret|temporaire|unique|a usage unique)|mot de passe (?:a usage unique|temporaire|unique)`,
		`codigo (?:de )?(?:verificacion|seguridad|validacion|acceso|activacion|autenticacion|autorizacion|un solo uso|temporal|unico|verificacao|seguranca|validacao|acesso|ativacao|autenticacao|autorizacao|uso unico|temporario|sms)`,
		`contrasena (?:de un solo uso|temporal|unica)|senha (?:de uso unico|temporaria|unica)|chave de seguranca|token`,
		`ma (?:so )?(?:xac (?:thuc|nhan|minh)|otp|kich hoat|bao mat|dang nhap|truy cap|pin)|mat khau (?:otp|(?:dung )?mot lan)`,
	) + `|(?:验证|校验|检验|动态|确认|认证|安全|随机|激活|通行|登[录陆])码|(?:动态|随机|短信|一次性?|临时|开门|门锁|入住)密码|动态口令|(?:验证|安全|登录|确认|访问|账户|帐户|apple id ?)代码` +
		`|(?:驗證|校驗|動態|確認|認證|安全|啟用|啟動|登入)碼|(?:動態|簡訊|一次性?|臨時)密碼|(?:驗證|安全|登入|確認|存取|帳號|帳戶|apple id ?)代碼` +
		`|認証(?:コード|番号|キー)|ワンタイム(?:パス(?:ワード)?|キー)|パスコード|暗証番号)` +
		`|(?:\b(ma) \d{4,8} de (?:xac (?:thuc|nhan|minh)|dang (?:nhap|ky)|kich hoat|hoan tat)\b)` +
		`|(` + words(`(?:[a-z0-9]+-)?codes?`, `codigos?`, `claves?`) + `|コード)`)

var (
	// vietnameseTan is no TAN of a German bank, which has only that word in capitals:
	// "giao hang tan nha", "Tan Binh", "TAN SON NHAT".
	vietnameseTan = regexp.MustCompile(`^(?:[Tt]an\b|TAN [A-Z]{2,}(?:[^A-Z0-9]|$))`)
	// germanTan is one even if the whole message is in capitals.
	germanTan = regexp.MustCompile(`^TAN (?:IST|LAUTET|FUE?R|ZU[MR])\b`)
)

func words(alternatives ...string) string {
	return `\b(?:` + strings.Join(alternatives, "|") + `)\b`
}

const (
	brackets = `[\s"'“”‘’«»‹›「」『』【】\[\](){}<>#_-]*`
	endOf    = `,，;；:!?！？。、\n`
	is       = `(?:is|are|lautet|ist|est(?: le)?|es(?: el)?|e|la)`
)

var (
	// From a label to its number: nothing, or the rest of the clause up to "is" or
	// a colon. A comma or dot inside a number does not end the clause.
	toNumber = regexp.MustCompile(`^(?:|(?:[^.` + endOf + `]|\.[^\s]|[,:]\d)*?(?:(?:^|[\s"')])` + is + `\s*:?|[为是為係はが]\s*:?|[:=>]|\s[-–—]))` + brackets + `$`)
	// From the label of another number directly to that number.
	toOwnNumber = regexp.MustCompile(`^\s*[.#]?\s*(?:` + is + `|[为是為係は])?\s*:?` + brackets + `$`)
	// From a number to its label: "is your Example", "作为".
	toLabel = regexp.MustCompile(`^` + brackets + `(?:la\s+` +
		`|\b(?:is (?:your|the|my|an?|secret)|ist (?:ihre?|deine?|der|die|das)|est (?:votre|ton|le)|es (?:tu|su|el|la)|e (?:o |a )?(?:seu|sua|teu|tua)|as(?: your| the| an?)?|als(?: ihre?n?| deine?n?)?|comme(?: votre| ton)?|como(?: tu| su| seu| o)?)(?: [^\s\d.()` + endOf + `]+){0,4} ` +
		`|(?:是|为|為|係|作为|作為|は|が|を)[^\d` + endOf + `]{0,30})$`)
	// A message that begins with its code need not say so: "[Shop] 482913 (login
	// code)". Shorter numbers there are years, rooms and the names of services.
	messageStart     = regexp.MustCompile(`^(?:[【\[][^】\]]*[】\]])*\s*$`)
	toLabelFromStart = regexp.MustCompile(`^[^的\d.` + endOf + `]{0,40}$`)
	endOfClause      = regexp.MustCompile(`^\s*(?:[.)` + endOf + `]|$)`)
	// From the number of a hotline to what it warns about: "95588 为您服务
	// 请勿泄露验证码", "800555 never share your code".
	warning = regexp.MustCompile(`[勿不別别泄洩索告见見]|保管|` + words(
		`never|not|don['’]?t|share|nie|niemals|nicht|teilen|ne|jamais|no|nunca|jamas|comparta\w*|nao|compartilh\w+|partilh\w+|khong|chia se`))

	numberPattern = regexp.MustCompile(`\d{3,4}(?: \d{3,4})+|[a-z0-9]*\d[a-z0-9]*(?:-[a-z0-9]+)*|[a-z]{1,3}(?:-[a-z0-9]*\d[a-z0-9]*)+`)
	shortened     = regexp.MustCompile(`^x{2,}\d`)
	// What follows a number that is an amount of money or part of a longer one.
	afterAmount = regexp.MustCompile(`^(?:[./:]\d|(?:[.,]\d+)* ?(?:[$€£¥₫元円圆圓块塊万萬]|(?:rmb|cny|usd|eur|vnd|d|k|jpy|hkd|twd|gbp|chf|cad|aud|sgd|brl|mxn)\b))`)
	// What follows a number of up to four digits that says how long or how many.
	afterQuantity = regexp.MustCompile(`^ ?(?:(?:min(?:ute[ns]?|utos|s)?|sec(?:onds?|s)?|hours?|hrs?|h|days?|uhr|stunden?|tagen?|heures?|jours?|horas?|dias?|segundos?|phut|giay|gio|ngay|[mg]b|points?|punkte|puntos|pontos|diem)\b|%|分(?:[钟鐘内以]|[^\p{Han}]|$)|小[时時]|時間|秒|天|日|[个個]|月|年|人|件|位|次|室)`)

	digitsOnly       = regexp.MustCompile(`^\d{4,8}$`)
	twoHalves        = regexp.MustCompile(`^(\d{3})[- ](\d{3})$|^(\d{4})-(\d{4})$`)
	afterInitial     = regexp.MustCompile(`^[A-Z]{1,3}-(\d{4,8})$`)
	lettersAndDigits = regexp.MustCompile(`^(?:[A-Z]+\d|\d+[A-Z])[A-Z0-9]*$`)
	inParts          = regexp.MustCompile(`^[A-Z0-9]{1,3}(?:-[A-Z0-9]{1,6}){1,3}$`)

	// What stands between the codes of a list. The separators outside the group may
	// also stand between a code and some other number, which then looks different.
	listed = regexp.MustCompile(`^` + brackets + `(?:([、/&+]|和|及|与|與|或|と|や|または|\b(?:and|or|und|oder|et|ou|y|o|va|hoac)\b)|[,，;；]|\s)` + brackets + `$`)

	// An offer calls its coupon just a code. A code may be saved too, and there are
	// savings banks, so these words alone make no offer.
	offer = regexp.MustCompile(`%|\boff\b|discount|checkout|rabatt|remise|reduction|descuento|desconto|\bgiam\b|割引|优惠|優惠` +
		`|\b(?:save|spare) (?:up to |bis zu |an? (?:extra |additional )?)?(?:[^\w\s]|(?:usd|eur|gbp) )?\d|\bsave (?:big|money|on)\b|\bspar(?:en|st|t)\b` +
		`|\beconomis(?:ez|er|e)\b|\bahorr(?:a|as|e|ar)\b|\b(?:economiz|poup)(?:a|e|ar)\b|\btiet kiem (?:den|toi|ngay|\d)` +
		`|円(?:引|オフ)|値引|[立即满滿][减減省]|[节節]省|[减減省] ?[$¥]?\d`)
)

type message struct {
	// written is folded, byte for byte, with the capital letters A to Z.
	folded, written []byte
	labels          []label
	numbers         []span
}

func readMessage(text string) message {
	m := message{}
	links := linkSpans(text)
	for index, character := range text {
		for len(links) > 0 && index >= links[0].end {
			links = links[1:]
		}
		folded := m.folded
		switch {
		case len(links) > 0 && index >= links[0].start:
			folded = append(folded, 0)
		case character == '\n':
			folded = append(folded, '\n')
		case '！' <= character && character <= '～' && !strings.ContainsRune("！，．；？", character):
			// The full-width forms of ASCII, except for the ends of clauses.
			character -= '！' - '!'
			fallthrough
		default:
			folded = textsearch.AppendFolded(folded, character)
		}
		added := folded[len(m.folded):]
		m.folded, m.written = folded, append(m.written, added...)
		if unicode.IsUpper(character) && len(added) == 1 && 'a' <= added[0] && added[0] <= 'z' {
			m.written[len(m.written)-1] = added[0] - 'a' + 'A'
		}
	}
	numbers := numberPattern.FindAllIndex(m.folded, -1)
	if numbers == nil {
		return m
	}
	for _, match := range labelPattern.FindAllSubmatchIndex(m.folded, -1) {
		if rest := m.written[match[0]:]; vietnameseTan.Match(rest) && !germanTan.Match(rest) {
			continue
		}
		for group, kind := range labelGroups {
			if start, end := match[2*group+2], match[2*group+3]; start >= 0 {
				m.labels = append(m.labels, label{kind: kind, start: start, end: end})
			}
		}
	}
	for _, match := range numbers {
		if number := (span{match[0], match[1]}); !m.isSomethingElse(number) {
			m.numbers = append(m.numbers, number)
		}
	}
	return m
}

// isSomethingElse reports whether the text next to a number says that it is an
// amount, a duration or another number with a label of its own.
func (m message) isSomethingElse(number span) bool {
	rest := m.folded[number.end:]
	if shortened.Match(m.folded[number.start:]) || afterAmount.Match(rest) ||
		number.end-number.start <= 4 && afterQuantity.Match(rest) {
		return true
	}
	labelled := false
	for _, label := range m.labels {
		if label.end <= number.start {
			labelled = label.kind == anotherNumber && toOwnNumber.Match(m.folded[label.end:number.start])
		}
	}
	return labelled
}

// codeOf returns the code that a label is about: the first one after it that it
// leads to, or else the last one before it.
func (m message) codeOf(label label) (span, string) {
	if label.kind == anotherNumber {
		return span{}, ""
	}
	var before span
	codeBefore := ""
	for _, number := range m.numbers {
		code := codeFrom(string(m.written[number.start:number.end]), label.kind)
		switch {
		case code == "":
		case number.end <= label.start:
			before, codeBefore = number, code
		case number.start >= label.end && toNumber.Match(m.folded[label.end:number.start]):
			return number, code
		}
	}
	if codeBefore != "" {
		between := m.folded[before.end:label.start]
		fromStart := len(codeBefore) >= 6 && messageStart.Match(m.folded[:before.start]) &&
			toLabelFromStart.Match(between) && endOfClause.Match(m.folded[label.end:])
		if (fromStart || toLabel.Match(between)) && !warning.Match(between) {
			return before, codeBefore
		}
	}
	return span{}, ""
}

// codeFrom returns a number as it is to be typed in, or "" if it does not look
// like a code of that kind.
func codeFrom(written string, kind labelKind) string {
	if digitsOnly.MatchString(written) {
		return written
	}
	length := len(strings.ReplaceAll(written, "-", ""))
	switch kind {
	case pickupCode:
		if inParts.MatchString(written) && 4 <= length && length <= 9 {
			return written
		}
		fallthrough
	case oneTimeCode:
		if lettersAndDigits.MatchString(written) && 4 <= length && length <= 8 {
			return written
		}
	}
	if match := twoHalves.FindStringSubmatch(written); match != nil {
		return strings.Join(match[1:], "")
	}
	if match := afterInitial.FindStringSubmatch(written); match != nil {
		return match[1]
	}
	return ""
}

// oneOfSeveral reports whether another number stands next to this one in a list.
func (m message) oneOfSeveral(number span) bool {
	for index := 1; index < len(m.numbers); index++ {
		first, second := m.numbers[index-1], m.numbers[index]
		if first != number && second != number {
			continue
		}
		if match := listed.FindSubmatchIndex(m.folded[first.end:second.start]); match != nil &&
			(match[2] >= 0 || first.end-first.start == second.end-second.start) {
			return true
		}
	}
	return false
}
