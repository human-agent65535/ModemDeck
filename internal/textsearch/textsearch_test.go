package textsearch

import (
	"strings"
	"testing"
)

func TestExcerptShowsWhatWasFoundInOneLine(t *testing.T) {
	t.Parallel()
	for _, test := range []struct{ name, text, query, want string }{
		{"short message", "明天停水", "停水", "明天[停水]"},
		{"first of several places", "停水通知：今天停水", "停水", "[停水]通知：今天停水"},
		{"far into a long message", "【供水公司】各位住户：因管道检修，本周六上午停水", "停水", "…管道检修，本周六上午[停水]"},
		{"words stay whole", "Your parcel could not be delivered today, the driver left it at the kiosk", "kiosk", "…left it at the [kiosk]"},
		{"one long word", "https://example.com/tracking/AB12CD34EF56GH78/kiosk", "kiosk", "…ng/AB12CD34EF56GH78/[kiosk]"},
		{"line breaks", "Hi\n\n  the code  is\r\n4711\n", "is 47", "Hi the code [is 47]11"},
		{"case", "Ihre ÜBERWEISUNG", "überweisung", "Ihre [ÜBERWEISUNG]"},
		{"no accents typed", "Mã xác thực của bạn", "xac thuc", "Mã [xác thực] của bạn"},
		{"accents typed", "Ma xac thuc cua ban", "xác thực", "Ma [xac thuc] cua ban"},
		{"accents as separate characters", "Ma\u0303 xa\u0301c thu\u031b\u0323c", "xac thuc", "Ma\u0303 [xa\u0301c thu\u031b\u0323c]"},
		{"one letter that counts as two", "Hauptstraße 5", "strasse", "Haupt[straße] 5"},
		{"half of such a letter", "Straße", "stras", "[Straß]e"},
		{"long rest", "停水" + strings.Repeat("水", 150), "停水", "[停水]" + strings.Repeat("水", 100) + "…"},
	} {
		excerpt := Find(test.text, Fold(test.query))
		if got := excerpt.Before + "[" + excerpt.Text + "]" + excerpt.After; got != test.want {
			t.Errorf("%s: %q, want %q", test.name, got, test.want)
		}
		if !Contains(test.text, Fold(test.query)) {
			t.Errorf("%s: Contains() = false for a text that has an excerpt", test.name)
		}
	}
	if Contains("Mã xác thực", Fold("xac nhan")) {
		t.Error("Contains() found words that are not there")
	}
}
