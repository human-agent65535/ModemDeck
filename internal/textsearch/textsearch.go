// Package textsearch finds text the way people look for it: neither case nor
// accents matter.
package textsearch

import (
	"bytes"
	"strings"
	"unicode"
	"unicode/utf8"
)

// plainLetters maps every lower-case Latin letter with an accent, stroke or
// ligature in Unicode (U+00C0 to U+024F, U+1E00 to U+1EFF) to plain letters.
var plainLetters = func() map[rune]string {
	table := make(map[rune]string)
	for plain, letters := range map[string]string{
		"a": "àáâãäåāăąǎǟǡǻȁȃȧḁạảấầẩẫậắằẳẵặ", "ae": "æǣǽ", "b": "ḃḅḇ", "c": "çćĉċčḉ",
		"d": "ðďđḋḍḏḑḓ", "e": "èéêëēĕėęěȅȇȩḕḗḙḛḝẹẻẽếềểễệ", "f": "ḟ", "g": "ĝğġģǧǵḡ",
		"h": "ĥħȟḣḥḧḩḫẖ", "i": "ìíîïĩīĭįıǐȉȋḭḯỉị", "j": "ĵǰ", "k": "ķǩḱḳḵ", "l": "ĺļľłḷḹḻḽ",
		"m": "ḿṁṃ", "n": "ñńņňǹṅṇṉṋ", "o": "òóôõöøōŏőơǒǫǭǿȍȏȫȭȯȱṍṏṑṓọỏốồổỗộớờởỡợ", "oe": "œ",
		"p": "ṕṗ", "r": "ŕŗřȑȓṙṛṝṟ", "s": "śŝşšșṡṣṥṧṩ", "ss": "ß", "t": "ţťŧțṫṭṯṱẗ", "th": "þ",
		"u": "ùúûüũūŭůűųưǔǖǘǚǜȕȗṳṵṷṹṻụủứừửữự", "v": "ṽṿ", "w": "ŵẁẃẅẇẉẘ", "x": "ẋẍ",
		"y": "ýÿŷȳẏẙỳỵỷỹ", "z": "źżžẑẓẕ",
	} {
		for _, letter := range letters {
			table[letter] = plain
		}
	}
	return table
}()

// Fold returns text as it is compared: in lower case, without accents, and with
// one ordinary space for all line breaks and other white space in a row.
func Fold(text string) string {
	folded := make([]byte, 0, len(text))
	for _, character := range text {
		folded = AppendFolded(folded, character)
	}
	return string(folded)
}

// AppendFolded adds one more character to a folded text.
func AppendFolded(folded []byte, character rune) []byte {
	switch {
	case 'A' <= character && character <= 'Z':
		return append(folded, byte(character-'A'+'a'))
	case ' ' < character && character < utf8.RuneSelf:
		return append(folded, byte(character))
	case '\u3400' <= character && character <= '\u9fff':
		return utf8.AppendRune(folded, character)
	case unicode.IsSpace(character):
		if bytes.HasSuffix(folded, []byte(" ")) {
			return folded
		}
		return append(folded, ' ')
	case unicode.In(character, unicode.Mn, unicode.Cf):
		return folded
	}
	character = unicode.ToLower(character)
	if plain, accented := plainLetters[character]; accented {
		return append(folded, plain...)
	}
	return utf8.AppendRune(folded, character)
}

// Contains reports whether the folded query occurs in text.
func Contains(text, foldedQuery string) bool {
	return strings.Contains(Fold(text), foldedQuery)
}

// Excerpt is the part of a text around what was found, for one line of a list:
// white space is single spaces, and an ellipsis marks what was left out.
type Excerpt struct {
	Before string `json:"before"`
	Text   string `json:"text"`
	After  string `json:"after"`
}

// The widths count a Chinese, Japanese or Korean character as two. What was
// found must be in sight at the width of a phone or of a narrow column.
const (
	excerptWidthBefore = 14
	excerptWidthAfter  = 200
)

// Find returns the first place where the folded query occurs in text.
func Find(text, foldedQuery string) Excerpt {
	folded := make([]byte, 0, len(text))
	// origins holds, for each byte of folded, where its character starts in text.
	origins := make([]int, 0, len(text))
	for index, character := range text {
		folded = AppendFolded(folded, character)
		for len(origins) < len(folded) {
			origins = append(origins, index)
		}
	}
	start := bytes.Index(folded, []byte(foldedQuery))
	if start < 0 || foldedQuery == "" {
		return Excerpt{}
	}
	last := origins[start+len(foldedQuery)-1]
	end := len(text)
	for _, origin := range origins[start+len(foldedQuery):] {
		if origin > last {
			end = origin
			break
		}
	}
	return Excerpt{
		Before: excerptBefore(text[:origins[start]]),
		Text:   singleSpaced(text[origins[start]:end]),
		After:  excerptAfter(text[end:]),
	}
}

func excerptBefore(text string) string {
	text = strings.TrimLeft(singleSpaced(text), " ")
	cut, width := len(text), 0
	for cut > 0 {
		character, size := utf8.DecodeLastRuneInString(text[:cut])
		if width += characterWidth(character); width > excerptWidthBefore {
			break
		}
		cut -= size
	}
	if cut == 0 {
		return text
	}
	rest := text[cut:]
	previous, _ := utf8.DecodeLastRuneInString(text[:cut])
	if next, _ := utf8.DecodeRuneInString(rest); insideWord(previous) && insideWord(next) {
		if _, whole, more := strings.Cut(rest, " "); more && whole != "" {
			rest = whole
		}
	}
	return "…" + strings.TrimLeft(rest, " ")
}

// insideWord reports whether character belongs to a word that spaces separate
// from the next one.
func insideWord(character rune) bool {
	return characterWidth(character) == 1 && (unicode.IsLetter(character) || unicode.IsDigit(character))
}

func excerptAfter(text string) string {
	text = strings.TrimRight(singleSpaced(text), " ")
	width := 0
	for index, character := range text {
		if width += characterWidth(character); width > excerptWidthAfter {
			return strings.TrimRight(text[:index], " ") + "…"
		}
	}
	return text
}

func singleSpaced(text string) string {
	var result strings.Builder
	space := false
	for _, character := range text {
		if unicode.IsSpace(character) {
			if !space {
				result.WriteByte(' ')
			}
			space = true
			continue
		}
		space = false
		result.WriteRune(character)
	}
	return result.String()
}

func characterWidth(character rune) int {
	if character >= '\u1100' {
		return 2
	}
	return 1
}
