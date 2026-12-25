// Package smstext reads what a person can do with the text of an SMS: copy a
// code, open a web address.
package smstext

import (
	"fmt"
	"net/netip"
	"regexp"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"
)

// Link is a web address in a message.
type Link struct {
	// Text is the address as the message has it.
	Text string `json:"text"`
	// URL is what to open. It has only ASCII characters.
	URL string `json:"url"`
	// Host is the domain that URL leads to.
	Host string `json:"host"`
}

// An address ends at white space, at Chinese, Japanese or Korean text, and at
// punctuation outside ASCII. One that has neither a scheme nor "www." needs a
// path and a usual top-level domain, or file names and numbers would pass.
var addressPattern = func() *regexp.Regexp {
	const (
		// Outside ASCII these are letters with their marks, and digits. The scripts
		// of East Asia come after U+2000.
		characters = `(?:[!#$%&'()*+,\-./0-9:;=?@A-Z\[\]_a-z~]|[^[:ascii:]\p{P}\p{S}\p{Z}\p{C}\p{Hangul}\x{2000}-\x{10ffff}])`
		domains    = `com|net|org|info|biz|edu|gov|mobi|app|dev|ai|io|co|me|cc|tv|ly|gl|gd|gg|to|im|be|asia|tk|` +
			`xyz|top|vip|shop|store|site|online|club|link|live|life|fun|icu|work|cloud|tech|page|ink|ltd|wang|win|` +
			`cn|hk|tw|mo|jp|kr|vn|sg|my|th|id|ph|in|de|at|ch|fr|lu|es|pt|it|nl|pl|cz|se|dk|fi|ie|gr|ro|hu|ru|ua|tr|` +
			`uk|eu|us|ca|mx|br|ar|cl|pe|au|nz|za|ae`
	)
	return regexp.MustCompile(`(?i:https?://|www\.)` + characters + `+|` +
		`(?i:(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+(?:` + domains + `))(?::\d+)?/` + characters + `*`)
}()

type linkSpan struct {
	Link
	start, end int
}

// Links returns the web addresses in text, in order.
func Links(text string) []Link {
	var links []Link
	for _, span := range linkSpans(text) {
		links = append(links, span.Link)
	}
	return links
}

func linkSpans(text string) []linkSpan {
	var spans []linkSpan
	for _, match := range addressPattern.FindAllStringIndex(text, -1) {
		start, end := match[0], match[0]+len(withoutEnding(text[match[0]:match[1]]))
		link, ok := parseLink(text[start:end])
		if !ok || !strings.Contains(link.Text, "://") && continuesWord(text[:start]) {
			continue
		}
		spans = append(spans, linkSpan{Link: link, start: start, end: end})
	}
	return spans
}

// withoutEnding cuts the punctuation of the sentence around an address.
func withoutEnding(address string) string {
	for {
		last := address[len(address)-1]
		switch {
		case strings.IndexByte(".,;:!?'", last) >= 0:
		case last == ')' && strings.Count(address, ")") > strings.Count(address, "("):
		case last == ']' && strings.Count(address, "]") > strings.Count(address, "["):
		default:
			return address
		}
		address = address[:len(address)-1]
	}
}

// continuesWord reports whether what follows before belongs to a longer word,
// such as the domain of an email address.
func continuesWord(before string) bool {
	last, _ := utf8.DecodeLastRuneInString(before)
	return before != "" && (last < utf8.RuneSelf && strings.ContainsRune("@._-/\\%&=+#~", last) || insideWord(last))
}

// insideWord reports whether a character is a letter or a digit. Those of East
// Asia, after U+2000, run on into an address without a space.
func insideWord(character rune) bool {
	return character < '\u2000' && (unicode.IsLetter(character) || unicode.IsDigit(character))
}

func parseLink(text string) (Link, bool) {
	scheme, rest, found := strings.Cut(text, "://")
	if !found {
		scheme, rest = "http", text
	}
	authorityEnd := strings.IndexAny(rest, "/?#")
	if authorityEnd < 0 {
		authorityEnd = len(rest)
	}
	user, address := "", rest[:authorityEnd]
	if at := strings.LastIndexByte(address, '@'); at >= 0 {
		user, address = address[:at+1], address[at+1:]
	}
	domain, port, hasPort := strings.Cut(address, ":")
	host, ok := asciiHost(domain)
	if !ok {
		return Link{}, false
	}
	if hasPort {
		if number, err := strconv.ParseUint(port, 10, 16); err != nil || number == 0 {
			return Link{}, false
		}
		port = ":" + port
	}
	return Link{
		Text: text,
		URL:  strings.ToLower(scheme) + "://" + escaped(user) + host + port + escaped(rest[authorityEnd:]),
		Host: host,
	}, true
}

// asciiHost returns a domain in lower case with its labels in ASCII. A single
// label or a number that is no IP address is not a host on the web.
func asciiHost(domain string) (string, bool) {
	labels := strings.Split(strings.ToLower(domain), ".")
	if len(labels) < 2 || labels[0] == "www" && len(labels) < 3 {
		return "", false
	}
	for index, label := range labels {
		if label == "" || strings.Trim(label, "-") != label {
			return "", false
		}
		ascii := true
		for _, character := range label {
			if character != '-' && !insideWord(character) {
				return "", false
			}
			ascii = ascii && character < utf8.RuneSelf
		}
		if !ascii {
			labels[index] = "xn--" + punycode(label)
		}
	}
	host := strings.Join(labels, ".")
	if last := labels[len(labels)-1]; '0' <= last[0] && last[0] <= '9' {
		if _, err := netip.ParseAddr(host); err != nil {
			return "", false
		}
	}
	return host, true
}

func escaped(text string) string {
	var result strings.Builder
	for index := range len(text) {
		if text[index] < utf8.RuneSelf {
			result.WriteByte(text[index])
		} else {
			fmt.Fprintf(&result, "%%%02X", text[index])
		}
	}
	return result.String()
}

// punycode encodes a label as https://www.rfc-editor.org/rfc/rfc3492#section-6.3
// describes, with the names used there.
func punycode(label string) string {
	const base, tMin, tMax, skew, damp = 36, 1, 26, 38, 700
	var output []byte
	characters := []rune(label)
	for _, character := range characters {
		if character < utf8.RuneSelf {
			output = append(output, byte(character))
		}
	}
	basic := len(output)
	handled := basic
	if basic > 0 {
		output = append(output, '-')
	}
	digit := func(value int) byte {
		return "abcdefghijklmnopqrstuvwxyz0123456789"[value]
	}
	n, delta, bias := rune(utf8.RuneSelf), 0, 72
	for handled < len(characters) {
		next := rune(utf8.MaxRune)
		for _, character := range characters {
			if character >= n && character < next {
				next = character
			}
		}
		delta += int(next-n) * (handled + 1)
		n = next
		for _, character := range characters {
			if character < n {
				delta++
			}
			if character != n {
				continue
			}
			q := delta
			for k := base; ; k += base {
				threshold := min(max(k-bias, tMin), tMax)
				if q < threshold {
					break
				}
				output = append(output, digit(threshold+(q-threshold)%(base-threshold)))
				q = (q - threshold) / (base - threshold)
			}
			output = append(output, digit(q))
			if handled == basic {
				delta /= damp
			} else {
				delta /= 2
			}
			handled++
			delta += delta / handled
			k := 0
			for ; delta > (base-tMin)*tMax/2; k += base {
				delta /= base - tMin
			}
			bias = k + (base-tMin+1)*delta/(delta+skew)
			delta = 0
		}
		delta++
		n++
	}
	return string(output)
}
