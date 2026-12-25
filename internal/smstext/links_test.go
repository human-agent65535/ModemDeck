package smstext

import (
	"slices"
	"strings"
	"testing"
)

func TestLinks(t *testing.T) {
	t.Parallel()
	for _, test := range []struct {
		text string
		// want holds the text, the URL if it differs from the text, and the host.
		want []Link
	}{
		// Addresses with a scheme.
		{"【中国联通】点击http://u.10010.cn/abc查看账单", []Link{{Text: "http://u.10010.cn/abc", Host: "u.10010.cn"}}},
		{"Track it at https://example.com/t/AB12?x=1&y=2.", []Link{{Text: "https://example.com/t/AB12?x=1&y=2", Host: "example.com"}}},
		{"（https://example.com/a）", []Link{{Text: "https://example.com/a", Host: "example.com"}}},
		{"(https://example.com/a)", []Link{{Text: "https://example.com/a", Host: "example.com"}}},
		{"See https://example.com/wiki/Port_(sea), please", []Link{{Text: "https://example.com/wiki/Port_(sea)", Host: "example.com"}}},
		{"HTTPS://WWW.EXAMPLE.COM/Path", []Link{{Text: "HTTPS://WWW.EXAMPLE.COM/Path", URL: "https://www.example.com/Path", Host: "www.example.com"}}},
		{"https://example.jp/abcへアクセスしてください", []Link{{Text: "https://example.jp/abc", Host: "example.jp"}}},
		{"http://example.com:8080/x#top", []Link{{Text: "http://example.com:8080/x#top", Host: "example.com"}}},
		{"https://example.com:65535/x", []Link{{Text: "https://example.com:65535/x", Host: "example.com"}}},
		{"Router: http://192.0.2.7/setup", []Link{{Text: "http://192.0.2.7/setup", Host: "192.0.2.7"}}},
		{"取件 https://example.com/a，投诉 https://example.org/b。", []Link{
			{Text: "https://example.com/a", Host: "example.com"}, {Text: "https://example.org/b", Host: "example.org"},
		}},
		{"Zahlen: https://example.de/ü/straße", []Link{{Text: "https://example.de/ü/straße", URL: "https://example.de/%C3%BC/stra%C3%9Fe", Host: "example.de"}}},
		{"زوروا https://example.com، أو https://example.org/a؟", []Link{
			{Text: "https://example.com", Host: "example.com"}, {Text: "https://example.org/a", Host: "example.org"},
		}},
		{"https://example.com/страница https://example.com/bu\u0308cher", []Link{
			{Text: "https://example.com/страница", URL: "https://example.com/%D1%81%D1%82%D1%80%D0%B0%D0%BD%D0%B8%D1%86%D0%B0", Host: "example.com"},
			{Text: "https://example.com/bu\u0308cher", URL: "https://example.com/bu%CC%88cher", Host: "example.com"},
		}},

		// The host is where the address really leads.
		{"https://95588.cn@evil.example/login", []Link{{Text: "https://95588.cn@evil.example/login", Host: "evil.example"}}},
		{"https://evil.example/95588.cn", []Link{{Text: "https://evil.example/95588.cn", Host: "evil.example"}}},
		{"https://evil.example?95588.cn/", []Link{{Text: "https://evil.example?95588.cn/", Host: "evil.example"}}},
		{"https://bücher.example/", []Link{{Text: "https://bücher.example/", URL: "https://xn--bcher-kva.example/", Host: "xn--bcher-kva.example"}}},
		{"https://аррӏе.com/id", []Link{{Text: "https://аррӏе.com/id", URL: "https://xn--80ak6aa92e.com/id", Host: "xn--80ak6aa92e.com"}}},

		// Addresses without a scheme.
		{"更多请看 www.example.com。", []Link{{Text: "www.example.com", URL: "http://www.example.com", Host: "www.example.com"}}},
		{"请点t.cn/A6x查询", []Link{{Text: "t.cn/A6x", URL: "http://t.cn/A6x", Host: "t.cn"}}},
		{"详情 95588.cn/abc。", []Link{{Text: "95588.cn/abc", URL: "http://95588.cn/abc", Host: "95588.cn"}}},
		{"Nhan qua tai bit.ly/3xYz9, so luong co han", []Link{{Text: "bit.ly/3xYz9", URL: "http://bit.ly/3xYz9", Host: "bit.ly"}}},
		{"Suivi : www.colis.example/fr/AB12 ou bbc.co.uk/news", []Link{
			{Text: "www.colis.example/fr/AB12", URL: "http://www.colis.example/fr/AB12", Host: "www.colis.example"},
			{Text: "bbc.co.uk/news", URL: "http://bbc.co.uk/news", Host: "bbc.co.uk"},
		}},

		// Not addresses.
		{"新版本 1.2.3 已发布，v2.0.1/beta 除外", nil},
		{"价格 3.14 元，合计 1.250,00/Monat", nil},
		{"已发给你 backup.zip 和 readme.md，在 docs/readme.md 里", nil},
		{"Write to office@example.com or office@example.com/list", nil},
		{"明天 24/7 营业，and/or 都行，12/26 见", nil},
		{"请登录 10086.cn 或 example.com 办理", nil},
		{"e.g./i.e., St.Gallen/Zürich, node.js/express", nil},
		{"https:// 之后没有内容，http://查询 也没有，http://localhost/x 打不开", nil},
		{"See www.example.com:use code 1234", nil},
		{"https://example.com:99999/path https://example.com:0/ https://example.com:80:443/", nil},
		{"https://bu\u0308cher.example/ https://example×.com/", nil},
	} {
		got := Links(test.text)
		want := slices.Clone(test.want)
		for index := range want {
			if want[index].URL == "" {
				want[index].URL = want[index].Text
			}
		}
		if !slices.Equal(got, want) {
			t.Errorf("Links(%q) = %+v, want %+v", test.text, got, want)
		}
		rest := test.text
		for _, link := range got {
			_, after, found := strings.Cut(rest, link.Text)
			if !found {
				t.Errorf("%q does not have %q where a client looks for it", test.text, link.Text)
			}
			rest = after
		}
	}
}
